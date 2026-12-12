# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for storing, updating, and finding users in a SQLite file.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'tempfile'
require 'dblayer'

describe 'User Operations' do
  before do
    @tmpfile = Tempfile.new('test.db')
    @db = DBLayer.new(@tmpfile.path)
  end

  after do
    @db.close
    @tmpfile.unlink
  end

  describe 'User creation' do
    it 'adds new user and can retrieve it' do
      user = @db.users.upsert(telegram_id: 100, level: UserStates.to_i(:regular), name: 'User100')

      refute_nil user.id

      found = @db.users.find_by_telegram_id(100)

      assert_equal 100, found.userid
      assert_equal 'User100', found.username
      assert_equal UserStates.to_i(:regular), found.privlevel
    end

    it 'updates username and privilege level when user exists' do
      user1 = @db.users.upsert(telegram_id: 101, level: UserStates.to_i(:regular), name: 'User101')
      user2 = @db.users.upsert(telegram_id: 101, level: UserStates.to_i(:privileged), name: 'User101Updated')

      assert_equal user1.id, user2.id
      assert_equal 'User101Updated', user2.username
      refute_predicate user2, :regular?
    end

    it 'handles long usernames' do
      long_name = 'u' * 500
      user = @db.users.upsert(telegram_id: 350, level: UserStates.to_i(:regular), name: long_name)

      found = @db.users.find_by_telegram_id(350)

      assert_equal long_name, found.username
      assert_equal long_name, user.username
    end

    it 'handles special characters in username' do
      special_name = 'user!@# $%^&*()'
      user = @db.users.upsert(telegram_id: 360, level: UserStates.to_i(:regular), name: special_name)

      found = @db.users.find_by_telegram_id(360)

      assert_equal special_name, found.username
      assert_equal special_name, user.username
    end

    it 'raises error for nil parameters' do
      assert_raises(ArgumentError) { @db.users.upsert(telegram_id: nil, level: 1, name: 'Bob') }
      assert_raises(ArgumentError) { @db.users.upsert(telegram_id: 123, level: nil, name: 'Bob') }
      assert_raises(ArgumentError) { @db.users.upsert(telegram_id: 123, level: :regular, name: nil) }
    end
  end

  describe 'User retrieval' do
    before do
      @user = @db.users.upsert(telegram_id: 400, level: UserStates.to_i(:regular), name: 'User400')
    end

    it 'finds existing user' do
      found = @db.users.find_by_telegram_id(400)

      assert_equal @user.id, found.id
      assert_equal 'User400', found.username
    end

    it 'returns nil for non-existent user' do
      assert_nil @db.users.find_by_telegram_id('nonexistent')
      assert_nil @db.users.find_by_telegram_id(nil)
    end
  end

  describe 'User collections' do
    before do
      @regular = @db.users.upsert(telegram_id: 500, level: UserStates.to_i(:regular), name: 'RegularUser')
      @privileged = @db.users.upsert(telegram_id: 501, level: UserStates.to_i(:privileged), name: 'PrivilegedUser')
    end

    it 'checks empty state' do
      new_db = DBLayer.new(':memory:')

      assert_empty new_db.users
      new_db.close
    end

    it 'lists all users' do
      users = @db.users.to_a

      assert_equal 2, users.size
      assert_equal [500, 501], users.map(&:userid).sort
    end

    it 'filters non-privileged users' do
      nonpriv = @db.users.regular

      assert_equal 1, nonpriv.size
      assert_equal 500, nonpriv.first.userid
    end
  end
end
