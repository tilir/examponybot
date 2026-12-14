# ExamPonyBot

ExamPonyBot runs programming exams in Telegram. A bot can run several exams
at once, and a student can enroll in more than one. Each exam has its own
question bank, registration window, assignments, grades, and delivery queue.

The current exam type is `peer_review`. It accepts answers, assigns peer
reviews, and calculates preliminary grades in three separate phases.

## Installation and setup

### Dependencies

You need Git, Ruby 3.2 or newer, and Bundler. GitHub Actions uses Ruby 3.3.
On Debian and Ubuntu, you can install these dependencies with APT.

```bash
sudo apt update
sudo apt install git ruby ruby-bundler
```

If Bundler builds native extensions from source, install a compiler and the
Ruby headers. Building the `sqlite3` gem against the system SQLite library also
requires the SQLite headers and `pkg-config`.

```bash
sudo apt install build-essential ruby-dev libsqlite3-dev pkg-config
```

Bundler installs all gems listed in the [Gemfile](Gemfile). They include
`telegram-bot-ruby`, `sqlite3`, `json`, and `net-http-persistent` (`~> 2.9`).
The test and lint tools include `rake`, `minitest` (6.1.0), `minitest-mock`,
`minitest-reporters`, `rubocop`, and its plugins `rubocop-minitest`,
`rubocop-performance`, and `rubocop-rake`. The bot accesses the database
through the `sqlite3` gem, so the `sqlite3` command-line tool is optional.

### Install and start the bot

```bash
git clone https://github.com/tilir/examponybot.git
cd examponybot
bundle config set --local path vendor/bundle
bundle install
```

If your system provides Bundler as `bundle3.3`, use that command in place of
`bundle` in the examples.

Get a Telegram bot token from `@BotFather`. For a new database, supply the
instructor's numeric Telegram user ID as `--admin-id`. The default database
is `exam.db` in the current directory.

```bash
bundle exec ruby ponybot.rb --token YOUR_BOT_TOKEN --database exam.db --admin-id YOUR_TELEGRAM_ID
```

The bot logs each outgoing Telegram message to the console as soon as Telegram
accepts it. Each log line shows the destination chat ID and the message text,
including registration confirmations, assigned questions, review assignments,
and grades. Failed sends show the chat ID and error type on standard error.
If the TLS connection closes during the handshake, the bot retries the send
up to twice. Persistent TLS failures are logged and processing continues.
Use `--verbose` to also see incoming commands and diagnostics.

On startup, the bot grants instructor privileges to `--admin-id` if the
database has no instructor. Open a private chat and use `/help` to see the
instructor commands immediately. Use `/register First Last` to set a display
name. A database with an existing instructor can be reopened without
`--admin-id`. Create an exam and add its questions before inviting students.

## Create an exam and add questions

Give each exam a short code. Use it in instructor and student commands
to identify the exam.

```text
/addexam cpp-winter peer_review
/addquestion cpp-winter 1 1 Explain how binary search works.
/addquestion cpp-winter 1 2 Explain how linear search works.
/addquestion cpp-winter 2 1 What is the time complexity of inserting at the start of an array?
/addquestion cpp-winter 2 2 What is the time complexity of inserting at the start of a linked list?
```

`peer_review` is the default type. Number questions and variants consecutively,
starting at 1. Each question must have the same number of variants. Reusing the
same question and variant numbers updates that exam's text before it starts.
The first successful `/startexam cpp-winter` validates and freezes its bank.

### Import questions from a file

`ponymaker.rb` imports questions into SQLite offline. Start each question
with a line containing `===` and separate its variants with lines containing
`---`. A variant can span multiple lines. See the [example question
file](test/example_exam.txt).

```bash
bundle exec ruby ponymaker.rb --file test/example_exam.txt --output exam.db --exam cpp-winter --type peer_review
```

The importer creates the named exam if needed. It validates and writes the
bank in one transaction and preserves existing users and question IDs.

## Run a peer-reviewed exam

1. **Register.** Use `/exams` to see exam codes, types, phases, and registrations.
   Send `/join cpp-winter` to register. Any Telegram account can join while that
   exam is accepting registrations. Joining one exam leaves enrollment in other
   exams independent. Use `/register First Last` to update your display name.
2. **Submit.** The instructor sends `/startexam cpp-winter`. The bot sends
   question variants to the students enrolled in that exam. A student submits
   an answer with `/answer cpp-winter 1 Answer text`. Submitting again replaces
   their answer to that question. Students can still join during this phase.
3. **Review.** The instructor sends `/startreview cpp-winter`. This closes
   registration and submissions for that exam. At least three students must
   have submitted answers so each can be assigned two distinct peers. A
   student submits a review with `/review 7 8 Explanation of the grade`.
   Assignment ID `7` already identifies the exam. Grades range from 1 to 10.
4. **Grade.** The instructor sends `/setgrades cpp-winter`. Students who
   submitted all their assigned reviews receive feedback and a preliminary
   grade. The bot averages and rounds the review scores for each answer,
   divides their sum by the number of questions, and rounds the result.
   Unanswered questions and answers with no reviews contribute zero points.
5. **Stop.** The instructor sends `/stopexam cpp-winter`. To run another exam,
   create it under another code in the same database.

The bot saves assignments and queues messages in SQLite before sending them.
`/retrydeliveries cpp-winter` resumes pending messages for that exam's current
stage. If the bot stops after Telegram accepts a message but before SQLite
records the acknowledgement, retrying may deliver it again. The instructor can
explicitly advance past pending deliveries with `/startreview cpp-winter force`
or `/setgrades cpp-winter force`.

### Additional commands

| Command | What it does |
| --- | --- |
| `/lookup_question cpp-winter 1` | Shows your assigned variant of question 1 |
| `/lookup_answer cpp-winter 1` | Shows your saved answer while the exam accepts submissions |
| `/lookup_review 7` | Shows your submitted review for assignment 7 |

The following commands require instructor privileges.

| Command | What it does |
| --- | --- |
| `/users` | Lists registered accounts and their Telegram IDs |
| `/questions cpp-winter` | Lists the exam's questions and variants |
| `/resendquestions cpp-winter ID` | Resends a student's assigned variants. An exact registered name also works |
| `/answerstat cpp-winter`, `/reviewstat cpp-winter` | Show statistics for the exam |
| `/answersof cpp-winter ID` | Shows a student's answers for the exam |
| `/reviewsof cpp-winter ID` | Shows the reviews a student wrote for the exam |
| `/reviewsfor cpp-winter ID` | Shows the reviews a student received for the exam |
| `/dumpdb` | Sends a text dump of the entire database |
| `/reload` | Reopens the database file |
| `/exit` | Confirms shutdown in the instructor's private chat and stops the bot process |

On shutdown, the bot acknowledges `/exit` to Telegram. If the acknowledgement
fails, the next start resumes polling past that command. Later updates remain
in Telegram's queue.

Use the numeric Telegram ID from `/users` if several students in an exam
share a display name. Changing names preserves existing memberships and
assigned variants.

### Upgrade a single-exam database

The bot migrates a single-exam database when it opens it. It keeps existing
exam, question, assignment, answer, and review IDs. Already registered students
are enrolled in the migrated exam, which becomes type `peer_review`. An
imported bank without an exam becomes a draft with code `exam`.

When the database contains only one exam, the exam code can be omitted from
commands such as `/startexam` and `/answer 1 ...`. In that setup, legacy
`/register [name]` also enrolls students. With multiple exams, use `/join`
and include the exam code in commands that act on an exam.

## Tests

The tests use a stand-in for the Telegram API and run without a bot token.
[GitHub Actions](.github/workflows/test.yml) runs the full suite on Ruby 3.3
on pushes to `master` and pull requests targeting `master`. You can also run
the workflow manually from the Actions tab.

```bash
bundle exec rake test TESTOPTS="-v"
bundle exec rake 'group[Smoke]'
bundle exec rake lint
```

## License

See [LICENSE](LICENSE) for the GNU Affero General Public License v3.
