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

  opts.on('--exam CODE', 'Exam code (defaults to exam)') do |code|
    raise OptionParser::InvalidArgument, 'invalid exam code' unless code.match?(/\A[a-z][a-z0-9_-]{0,39}\z/i)

    options[:exam] = code.downcase
  end

  opts.on('--type TYPE', 'Exam type for a new exam',
          "Available types: #{ExamWorkflows::TYPES.keys.join(', ')} (default: #{ExamWorkflows::DEFAULT})") do |type|
    options[:type] = type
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
  existing = db.exams.all
  exam = options[:exam]
  raise ArgumentError, 'Specify --exam CODE when the database contains several exams' if exam.nil? && existing.size > 1

  exam ||= existing.first&.name || 'exam'
  imported = QuestionImporter.new(filename: options[:file], db: db, exam: exam, type: options[:type]).import!
  puts "Imported #{imported} question variants for #{exam} into #{options[:db]}"
rescue ArgumentError, DBLayerError, SQLite3::Exception, SystemCallError => e
  abort "Import failed: #{e.message}"
ensure
  db&.close
end
