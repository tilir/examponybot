# Working on ExamPonyBot

ExamPonyBot is a Ruby Telegram bot for exams with multiple independent exams
per SQLite database. See [the README](readme.md) for setup and the instructor
and student workflows.

## Code map

- `ponybot.rb` starts the Telegram client. `lib/handlers.rb` handles commands
  and exam workflows. Each role declares an explicit list of Telegram commands.
- `ponymaker.rb` imports questions offline through `lib/importer.rb`. Both
  the importer and `/addquestion` use the question collection.
- `lib/dblayer.rb` owns the SQLite connection and transactions.
  `lib/dbcollections.rb` holds queries and writes. `lib/dbstructure.rb`
  defines records with no database access.
- `lib/exam_workflows.rb` defines exam types, their phase permissions, and
  how they accept submissions, assign reviews, and calculate grades.
- `lib/schema.rb` defines the persisted schema and migrates single-exam databases. `lib/examstate.rb` and
  `lib/userstate.rb` map stored integer codes to Ruby symbols.
- `lib/logged_telegram_api.rb` logs outgoing messages with the destination chat
  ID after Telegram accepts the send. `--verbose` adds incoming command logs
  and diagnostics. Keep bot tokens out of logs.
- `lib/exam_deliveries.rb` sends queued exam messages. Prepare assignments
  and queue their notifications in one transaction before calling Telegram.

## Development and verification

The Gemfile requires Ruby 3.2 or newer and pins Minitest to 6.1.0.
GitHub Actions uses Ruby 3.3.

```bash
bundle install
bundle exec rake test TESTOPTS="-v"
bundle exec rake 'group[Smoke]'
bundle exec rake lint
```

The full suite reads its file list from `Rakefile`. Add new test files to
that list so CI runs them. `test/basic_smoke.rb` covers the exam from question
import through grading. Tests use the fake Telegram API in `lib/pseudoapi.rb`
or Minitest mocks, so they run without a bot token. Use an in-memory or
temporary database for local verification. `test/example_exam.txt` is the
sample input for import tests.

## Storage conventions

- Scope question banks, memberships, answer and review queries, and deliveries
  to the selected exam. Keep SQL in the collections and reports. Keep record construction and
  read methods free of writes.
- Distinguish the Telegram user ID (`users.userid`) from the SQLite user ID
  (`users.id`). Use the SQLite ID for relationships between records.
- Preserve existing row IDs when editing records referenced by assignments,
  answers, or reviews. For schema changes, verify that a database created
  by an earlier version still opens and retains its data.
