# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Shared Minitest setup and fake Telegram users for bot tests.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'minitest/reporters'
require 'handlers'
require 'pseudoapi'

Minitest::Reporters.use! Minitest::Reporters::SpecReporter.new

DB_PATH = 'smoke.db'

module PonyBotTestHelper
  def setup_test_env
    @handler = Handler.new(DB_PATH, admin_id: 167_346_988)
    @dbl = @handler.dbl
    @api = PseudoApi.new
    @prepod = PseudoTGUser.new(167_346_988, 'Tilir')
    @student1 = PseudoTGUser.new(10_002, 'student1')
    @student2 = PseudoTGUser.new(10_003, 'student2')
    @student3 = PseudoTGUser.new(10_004, 'student3')
    @student4 = PseudoTGUser.new(10_005, 'razdolb')
    @student5 = PseudoTGUser.new(10_006, 'uber_razdolb')
    @chat = PseudoChat.new(1)
  end

  def cleanup_test_env
    @handler.shutdown
    FileUtils.rm_f(DB_PATH)
  end

  def register_privuser
    event = PseudoMessage.new(@prepod, @chat, '/register')
    @handler.process_message(@api, event)
  end
end

module Minitest
  class Spec
    include PonyBotTestHelper
  end
end
