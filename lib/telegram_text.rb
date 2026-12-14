# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Splits plain Telegram text into messages within the platform limit.
#------------------------------------------------------------------------------

module TelegramText
  def self.chunks(text)
    units = 0
    text.each_char.with_object([String.new]) do |character, parts|
      width = character.ord > 0xffff ? 2 : 1
      if units + width > 4096
        parts << String.new
        units = 0
      end
      parts.last << character
      units += width
    end
  end
end
