#!/usr/bin/env ruby
# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Command-line importer for preparing a question database offline.
#------------------------------------------------------------------------------

require 'bundler/setup'
require 'optparse'
require_relative 'lib/importer'
require_relative 'lib/dblayer'

options = {}
OptionParser.new do |opts|
  opts.banner = 'Usage: ./ponymaker.rb -f questions.txt -o exam.db'

  opts.on('-fFILE', '--file=FILE', 'Input question file') do |f|
    options[:file] = f
  end

  opts.on('-oDB', '--output=DB', 'Output database file') do |db|
    options[:db] = db
  end
end.parse!

unless options[:file] && options[:db]
  warn 'Please specify input file (-f) and data base (-o)'
  exit 1
end

begin
  db = DBLayer.new(options[:db])
  imported = QuestionImporter.new(filename: options[:file], db: db).import!
  puts "Imported #{imported} question variants into #{options[:db]}"
rescue ArgumentError, DBLayerError, SQLite3::Exception, SystemCallError => e
  abort "Import failed: #{e.message}"
ensure
  db&.close
end
