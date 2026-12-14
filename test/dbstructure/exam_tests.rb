# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for exam creation, state changes, and the single-exam constraint.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'dblayer'

describe DBCollections::Exams do
  before do
    @db = DBLayer.new(':memory:')
  end

  after do
    @db.close
  end

  it 'creates a stopped exam with a persistent identity' do
    assert_empty @db.exams
    assert_nil @db.exams.find_by_name('exam')

    exam = @db.exams.create('exam')

    assert_kind_of Integer, exam.id
    assert_equal 'exam', exam.name
    assert_equal :stopped, exam.state
    assert_equal exam, @db.exams.find_by_name('exam')
  end

  it 'returns the saved state as a new record' do
    exam = @db.exams.create('exam')
    started = @db.exams.set_state(exam.id, :answering)

    assert_equal exam.id, started.id
    assert_equal :stopped, exam.state
    assert_equal :answering, started.state
    assert_equal started, @db.exams.find_by_name('exam')
    assert_includes started.to_s, 'State: answering (1)'
  end

  it 'creates multiple exams and rejects duplicate codes and unsupported types' do
    first = @db.exams.create('first')
    second = @db.exams.create('second', type: 'peer_review')

    assert_equal 'peer_review', first.type
    assert_equal 'peer_review', second.type
    assert_nil @db.exams.create('FIRST')
    assert_equal [first, second], @db.exams.all
    assert_equal second, @db.exams.find_by_name('SECOND')
    assert_raises(ArgumentError) { @db.exams.create('third', type: 'unknown') }
  end
end
