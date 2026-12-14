#!/usr/bin/env ruby
# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Telegram bot entry point. Parses options and dispatches incoming messages.
#------------------------------------------------------------------------------

require 'bundler/setup'
require 'optparse'
require 'telegram/bot'
require_relative 'lib/handlers'
require_relative 'lib/logged_telegram_api'
require_relative 'lib/telegram_exit'

def parse_options
  options = {}
  options[:dbname] = 'exam.db'

  OptionParser.new do |opts|
    opts.banner = 'Usage: ./ponybot.rb [options]'

    opts.on('-t', '--token TOKEN', 'Your bot token (mandatory)') do |v|
      options[:token] = v
    end

    opts.on('-b', '--database NAME', "Database name. Default: #{options[:dbname]}.") do |v|
      options[:dbname] = v
    end

    opts.on('--admin-id ID', 'Create the first instructor with this Telegram ID on startup.') do |id|
      raise OptionParser::InvalidArgument, 'expected a numeric Telegram ID' unless id.match?(/\A[1-9][0-9]{0,15}\z/)

      options[:admin_id] = id.to_i
    end

    opts.on('-v', '--[no-]verbose', 'Log incoming commands and diagnostics.') do |v|
      options[:verbose] = v
    end

    opts.on('-h', '--help', 'Prints this help.') do
      puts opts
      exit
    end
  end.parse!

  raise 'You need to specify token' if options[:token].nil?

  options
end

def main
  STDOUT.sync = true
  STDERR.sync = true
  options = parse_options
  Logger.set_verbose options[:verbose]
  Handler.new(options[:dbname], admin_id: options[:admin_id]) do |handler|
    unless handler.dbl.users.administrator?
      abort 'Specify --admin-id ID to initialize the instructor for this database'
    end

    finish = false
    Telegram::Bot::Client.run(options[:token]) do |bot|
      bot.options[:allowed_updates] = %w[message callback_query]
      api = LoggedTelegramApi.new(bot.api)
      shutdown = TelegramExit.new(bot, handler.dbl.telegram_exit_offsets, options[:token])
      shutdown.resume
      loop do
        begin
          bot.listen do |event|
            begin
              case event
              when Telegram::Bot::Types::Message
                next unless event.from && event.chat.type == 'private'

                finish = handler.process_message(api, event)
              when Telegram::Bot::Types::CallbackQuery
                finish = handler.process_callback(api, event)
              else
                next
              end
              if finish
                shutdown.remember
                api.send_message(chat_id: event.from.id, text: 'Bot is shutting down.')
              end
            rescue Telegram::Bot::Exceptions::ResponseError => e
              Logger.error("Telegram API error #{e.error_code} for user #{event.from.id}")
            rescue StandardError => e
              Logger.error("Unhandled error while processing update: #{e.class}")
              Logger.print(e.backtrace&.join("\n"))
            end
            break if finish
          end

          if finish
            shutdown.confirm
            break
          end

        rescue Faraday::SSLError,
               Faraday::ConnectionFailed,
               Faraday::TimeoutError,
               Net::OpenTimeout,
               Net::ReadTimeout,
               Errno::ECONNRESET,
               EOFError => e
          Logger.error("Telegram connection error: #{e.class}: #{e.message}")
          next
        end
      end
    end
  end
end

# main program start
main
