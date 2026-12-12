# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Writes bot activity and errors to the console.
#------------------------------------------------------------------------------

class Logger
  @@verbose = false

  def self.set_verbose(value)
    @@verbose = !!value
  end

  def self.verbose?
    @@verbose
  end

  def self.print(message)
    info(message) if verbose?
  end

  def self.info(message)
    $stdout.puts(message)
  end

  def self.error(message)
    $stderr.puts(message)
  end
end
