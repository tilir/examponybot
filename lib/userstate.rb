# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Maps stored user privilege codes to Ruby symbols and back.
#------------------------------------------------------------------------------

module UserStates
  STATES = {
    privileged: 0,
    regular: 1,
    nonexistent: 2
  }.freeze

  NAMES = STATES.invert.freeze

  def self.to_i(name)
    STATES.fetch(name) { raise ArgumentError, "Unknown user state name: #{name.inspect}" }
  end

  def self.to_sym(code)
    NAMES.fetch(code) { raise ArgumentError, "Unknown user state code: #{code.inspect}" }
  end

  def self.valid?(val)
    STATES.key?(val) || NAMES.key?(val)
  end
end
