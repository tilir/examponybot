# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for user records, role predicates, and user collection queries.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'dblayer'

describe User do
  it 'exposes the role of a record without a database connection' do
    privileged = User.new(1, 100, 'Admin', UserStates.to_i(:privileged))
    regular = User.new(2, 200, 'Student', UserStates.to_i(:regular))
    nonexistent = User.new(nil, 300, nil, UserStates.to_i(:nonexistent))

    assert_predicate privileged, :privileged?
    refute_predicate privileged, :regular?
    assert_equal :regular, regular.level
    assert_predicate regular, :regular?
    refute_predicate regular, :nonexistent?
    assert_predicate nonexistent, :nonexistent?
    refute_predicate nonexistent, :privileged?
  end
end

describe DBCollections::Users do
  before do
    @db = DBLayer.new(':memory:')
  end

  after do
    @db.close
  end

  it 'bootstraps the instructor once and preserves the existing profile' do
    user = @db.users.upsert(telegram_id: 100, level: :regular, name: 'Instructor')
    administrator = @db.users.bootstrap_administrator(100)

    assert_equal user.id, administrator.id
    assert_equal user.username, administrator.username
    assert_predicate administrator, :privileged?
    assert_nil @db.users.bootstrap_administrator(200)
    assert_nil @db.users.find_by_telegram_id(200)
  end

  it 'distinguishes the Telegram ID from the database ID' do
    user = @db.users.upsert(telegram_id: 100, level: :privileged, name: 'Admin')

    assert_equal user, @db.users.find_by_telegram_id(100)
    assert_nil @db.users.find_by_telegram_id(user.id)
    assert_nil @db.users.find_by_telegram_id(999)
    assert_equal [100], @db.users.map(&:userid)
  end

  it 'respects predicates during enumeration' do
    @db.users.upsert(telegram_id: 200, level: :regular, name: 'Student')

    assert_predicate @db.users, :any?
    refute @db.users.any?(&:privileged?)
    assert @db.users.any?(&:regular?)
  end

  it 'changes an existing user name without changing the user role' do
    user = @db.users.upsert(telegram_id: 100, level: :privileged, name: 'Admin')
    renamed = @db.users.update_name(user.id, 'New name')

    assert_equal user.id, renamed.id
    assert_equal 'New name', renamed.username
    assert_predicate renamed, :privileged?
    assert_equal renamed, @db.users.find_by_telegram_id(100)
  end
end
