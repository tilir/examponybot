# ExamPonyBot

ExamPonyBot is a Telegram bot for running programming exams with peer review.
It assigns each student a random variant of each question, collects answers,
assigns them for review, and sends students feedback and preliminary grades.
Users, questions, answers, and reviews are stored in SQLite. Each database
supports one exam.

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

Open a private chat with the bot using the instructor's Telegram account and
send `/register First Last`. Only the configured ID can register the first
instructor. A database with an existing instructor can be reopened without
`--admin-id`. Send `/addexam` and add questions before inviting students.

## Preparing questions

Add questions in the chat with `/addquestion question_number variant_number text`.
Number questions and variants consecutively, starting at 1. Each question
must have the same number of variants. Reusing the same question and variant
numbers replaces the question text before the exam starts. The first successful
`/startexam` validates and freezes the bank for the lifetime of the exam.

```text
/addquestion 1 1 Explain how binary search works.
/addquestion 1 2 Explain how linear search works.
/addquestion 2 1 What is the time complexity of inserting at the start of an array?
/addquestion 2 2 What is the time complexity of inserting at the start of a linked list?
```

The `/questions` command lists the questions and warns if the number of
entries differs from the expected count.

### Import questions from a file

`ponymaker.rb` imports questions into SQLite offline. Start each question
with a line containing `===` and separate its variants with lines containing
`---`. A variant can span multiple lines. See the [example question
file](test/example_exam.txt).

```bash
bundle exec ruby ponymaker.rb --file test/example_exam.txt --output exam.db
```

The importer validates and writes the bank in one transaction. It reports the
number of variants written and preserves existing users and question IDs.
After importing into a new database, start the bot with `--admin-id`, register
the instructor, and send `/addexam`.

## Running an exam

1. **Register students.** After the instructor sends `/addexam`, any Telegram
   account can send `/register First Last` in a private chat with the bot.
   Students who register during the answer phase receive their questions.
   The first successful `/startreview` closes registration for that exam.
2. **Collect answers.** The instructor sends `/startexam`. The bot sends
   questions to registered students. A student can submit an answer with
   `/answer 1 Answer text`, for example. Submitting again replaces the
   previous answer to that question.
3. **Assign peer reviews.** The instructor sends `/startreview` to close
   answer submissions and send out review assignments. Students who
   submitted at least one answer are eligible to review. At least three
   students must submit answers for each answer to go to two distinct peers.
   A student can submit a review with `/review 7 8 Explanation of the grade`.
   Here, `7` is the assignment ID from the bot's message and `8` is an
   integer grade from 1 to 10.
4. **Send grades.** The instructor sends `/setgrades` to close review
   submissions. Students who submitted all their assigned reviews receive
   feedback on their answers and a preliminary grade. The bot averages and
   rounds the review scores for each answer, divides the sum by the total
   number of exam questions, and rounds the result. Unanswered questions
   and answers with no reviews contribute zero points.
5. **Stop the exam.** The instructor sends `/stopexam` to stop the exam.
   Use a new database file for the next exam.

The bot saves assignments and queues messages in SQLite before sending them.
If delivery fails, `/retrydeliveries` resumes the current stage's pending
messages, including after a restart. Telegram rate limits may delay a retry.
If the bot stops after Telegram accepts a message but before SQLite records
the acknowledgement, retrying may deliver that message again.
`/startreview` and `/setgrades` pause when the current stage has pending
messages. The instructor can explicitly advance with `/startreview force`
or `/setgrades force`.
For an exam left in review by an older version, `/startreview` can rebuild
the delivery queue and retain valid review assignments.

### Commands for students

| Command | What it shows |
| --- | --- |
| `/help` | Help for your current role |
| `/lookup_question 1` | Your assigned variant of question 1 |
| `/lookup_answer 1` | Your saved answer to question 1 while the bot is accepting answers |
| `/lookup_review 7` | Your submitted review for assignment 7 during the review phase |

### Additional commands for instructors

| Command | What it does |
| --- | --- |
| `/users` | Lists users and their Telegram IDs |
| `/resendquestions ID` or `/resendquestions First Last` | Resends a student's assigned question variants |
| `/retrydeliveries` | Retries pending messages for the current stage |
| `/answerstat`, `/reviewstat` | Shows answer and review statistics |
| `/answersof ID` | Shows a student's answers |
| `/reviewsof ID` | Shows the reviews a student wrote |
| `/reviewsfor ID` | Shows the reviews a student received |
| `/dumpdb` | Sends a text dump of the database |
| `/reload` | Reopens the database file |
| `/exit` | Stops the bot process |

For commands that take an `ID`, use the numeric Telegram ID listed by `/users`.
When resending questions by name, enter the student's exact registered name.
Use the Telegram ID when several students share a name. The command keeps the
existing assignments and reports how many messages Telegram accepted.
Changing a registered name preserves the student's assigned variants. If an
older version assigned several variants of one question, the first assignment
is used for lookup, answer submission, and resending.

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
