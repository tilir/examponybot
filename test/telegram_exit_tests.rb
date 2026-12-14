# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests offset confirmation and recovery after /exit.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'minitest/mock'
require 'tmpdir'
require 'dblayer'
require 'telegram_exit'

describe TelegramExit do
  let(:bot_class) { Struct.new(:api, :options) }

  it 'confirms the shutdown update and leaves later updates pending' do
    db = DBLayer.new(':memory:')
    queued_updates = [41, 42]
    api = Object.new
    api.define_singleton_method(:get_updates) do |offset:, limit:, timeout:|
      raise 'Unexpected confirmation request' unless [offset, limit, timeout] == [42, 1, 0]

      queued_updates.reject! { |id| id < offset }
      queued_updates.first(limit)
    end
    shutdown = TelegramExit.new(bot_class.new(api, { offset: 42 }), db.telegram_exit_offsets, '100:fixture')

    shutdown.remember
    shutdown.confirm

    assert_equal [42], queued_updates
    assert_nil db.telegram_exit_offsets.pending('100', Time.now.to_i)
  ensure
    db&.close
  end

  it 'restores an unconfirmed offset when restarting after a failed request' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'exam.db')
      db = DBLayer.new(path)
      unavailable = Object.new
      def unavailable.get_updates(**)
        raise Faraday::ConnectionFailed, 'simulated failure'
      end
      shutdown = TelegramExit.new(bot_class.new(unavailable, { offset: 42 }), db.telegram_exit_offsets, '100:fixture')
      shutdown.remember
      _, errors = capture_io { shutdown.confirm }
      db.close

      assert_includes errors, 'will resume at offset 42'

      db = DBLayer.new(path)
      telegram = Minitest::Mock.new
      telegram.expect(:get_updates, [42], offset: 42, limit: 1, timeout: 0)
      other_bot = bot_class.new(telegram, { offset: 0 })
      TelegramExit.new(other_bot, db.telegram_exit_offsets, '200:fixture').resume

      assert_equal 0, other_bot.options[:offset]

      restarted = bot_class.new(telegram, { offset: 0 })
      TelegramExit.new(restarted, db.telegram_exit_offsets, '100:rotated').resume

      assert_equal 42, restarted.options[:offset]
      assert_nil db.telegram_exit_offsets.pending('100', Time.now.to_i)
      telegram.verify
    ensure
      db&.close
    end
  end
end
