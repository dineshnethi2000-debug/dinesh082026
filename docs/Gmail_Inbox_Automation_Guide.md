---
title: "Gmail Inbox Triage Automation: Highlights, Safe Drafts and a Daily Voice Note"
---

# 1. Purpose

A job search fills an inbox with recruiter emails, interview invites, background-check requests and a large volume of job alerts. The emails that need a reply are easy to miss.

This automation does three things each time it runs:

1. Scans the inbox and **highlights the emails that need action**, most urgent first.
2. Creates **Gmail drafts** for the ones that need a reply.
3. Produces a **voice note** (under 90 seconds) summarising the highlights.

**Safety rule: nothing is ever sent automatically.** The automation only reads mail and creates drafts. The owner reviews each draft and presses Send.

# 2. Workflow

| Step | What happens | Tool |
|---|---|---|
| 1. Scan | Search the last 24 hours, plus older threads that are still waiting on an action | Gmail connector: `search_threads` |
| 2. Filter | Exclude job-alert senders, promotions, "you shared Google data" notices and newsletters | Gmail search operators |
| 3. Read | Open each candidate thread in full before judging it. Search previews are only snippets | `get_thread` |
| 4. Check existing drafts | List drafts first so no duplicate is created | `list_drafts` |
| 5. Check sent mail | A reply may already have been sent, in which case no draft is needed | `search_threads` with `in:sent` |
| 6. Draft | Create reply drafts on the original thread, addressed from the thread's own headers | `create_draft` with `replyToMessageId` |
| 7. Voice note | Write a short script, synthesise it to speech, export as MP3 | Kokoro TTS (`kokoro-onnx`) and `ffmpeg` |
| 8. Verify | Compare drafts and highlights to the source emails, and confirm nothing was sent | `list_drafts`, `search_threads` with `in:sent` |

## 2.1 What counts as "needs action"

- A recruiter or employer asks for details, documents or a reply.
- An interview or assessment is scheduled, needs rescheduling, or has a deadline.
- A request the user already answered but that has had no response (a follow-up is due).
- An account or profile deadline, such as a profile that will be deleted.
- A background-check or onboarding request.

What is skipped: job-board alerts and digests, promotions, sign-in and security notices that need no action, and rejections (reported as "no action needed").

## 2.2 Ranking

Order by deadline first, then by whether someone is waiting on the user, then by how close the opportunity is to an offer or joining.

# 3. Safety and privacy rules

| Rule | Why |
|---|---|
| Create drafts only; never call send, reply or forward | The owner must confirm every outgoing email |
| Personal values the user has not given for this run (current or expected salary, notice period, availability) go in `[brackets]` | The automation must not guess facts about the user. Earlier replies can disagree with each other |
| Copy email addresses only from `get_thread` results | Search previews can drop dots before the `@`, so a draft could reach the wrong person |
| Check existing drafts and sent mail before drafting | Prevents duplicate drafts and replies to threads already answered |
| Do not repeat sensitive identifiers (ID numbers, date of birth, bank details) in drafts or in the voice note | A reply should only contain what the recipient asked for and the user chose to share |
| Treat unusual requests with caution | Example: an email asking for salary and home address for a role that does not match the user's profile is flagged, not answered |
| Plain-text bodies in drafts | The draft tool does not accept Markdown |

# 4. The prompt

Paste this into Claude with the Gmail connector enabled:

```
Scan my Gmail from the last 24 hours, plus any still-pending action items.
1. List the emails that need my action, most urgent first. Skip job alerts and promotions.
2. Create Gmail drafts for those that need a reply. Don't create duplicates of existing drafts.
3. Never send any email without my confirmation.
4. Don't guess my CTC, notice period or availability. Put them in [brackets].
5. Make a voice note of the highlights, under 90 seconds.
```

# 5. Draft templates

Placeholders in `[brackets]` are filled in by the owner before sending.

**Reschedule follow-up**

```
Hi <name>,

I am following up on my request to reschedule the <role/company> interview.
Please let me know if the opportunity is still open.

If it is, could you please share a new slot? My availability: [add your available dates and times].

Thank you.
```

**Recruiter details request**

```
Hi <name>,

Thank you for reaching out. I am interested in the <role> opportunity. Please find my updated resume attached and my details below.

Total experience: [value]
Current CTC: [value]
Expected CTC: [value]
Notice period / LWD: [value]
Current location: [value]
Preferred location: [value]
```

**Link or form not working**

```
Hi Team,

Following up on my earlier email. I could not open the form link and have not received an updated one.
Could you please share a working link, or tell me if I can reply with the details instead?
```

# 6. Voice note

- Script: about 150 to 190 words, one idea per sentence, ordered by urgency. It ends by stating that nothing has been sent.
- Speech: Kokoro (`kokoro-onnx`, voice `af_heart`), which runs offline on CPU. No text-to-speech engine was installed in the sandbox, so it was installed with `pip install kokoro-onnx soundfile`, plus the model file `kokoro-v1.0.onnx` and `voices-v1.0.bin` from the project's GitHub release.
- Pronunciation: company names that are read badly are spelled phonetically in the script (for example "K P M G").
- Output: WAV converted to 96 kbps MP3 with `ffmpeg`. The two runs produced notes of 78 seconds and 71 seconds.

```python
import numpy as np, soundfile as sf
from kokoro_onnx import Kokoro

k = Kokoro("kokoro-v1.0.onnx", "voices-v1.0.bin")
chunks = []
for text in script_parts:                      # list of short sentences
    samples, sr = k.create(text, voice="af_heart", speed=1.05, lang="en-us")
    chunks += [samples, np.zeros(int(sr * 0.35), dtype=samples.dtype)]
sf.write("highlights.wav", np.concatenate(chunks), sr)
# ffmpeg -i highlights.wav -b:a 96k highlights.mp3
```

# 7. Results from the first runs

| Run | Result |
|---|---|
| First run (17 Dec) | Highlighted interview reschedules, recruiter requests and deadlines. Saved drafts for two recruiter emails. Two reschedule drafts were declined by the user at approval time, so they were not created. A voice note was produced |
| Second run (21 Dec) | Found that the two recruiter drafts had already been sent by the owner, so no duplicates were made. Created three drafts (a form-link follow-up and two reschedule follow-ups with availability left in brackets). Flagged one suspicious request. Produced a 71-second voice note. Verified no mail was sent |

Lessons:

- A first attempt at an action can be declined at approval time. The automation stops, reports it, and asks how to proceed instead of retrying.
- Listing drafts and sent mail at the start of each run is what makes daily repetition safe.
- Follow-up drafts for requests that are many days old should say "please let me know if the opportunity is still open", because the other side may have moved on.

# 8. Running it every day

Scheduled tasks inside Claude need a paid plan, so these are the options:

| Option | Cost | Automatic | Output |
|---|---|---|---|
| 1. Daily phone reminder plus the saved prompt in section 4 | Free | No (one tap and a paste) | Highlights, drafts and voice note |
| 2. Google Apps Script with a time trigger | Free within Google quotas | Yes | Rule-based highlights and template drafts, no voice note |
| 3. Own pipeline on AWS: EventBridge, Lambda, Gmail API, a language model, Amazon Polly | Usage-based plus build time | Yes | Highlights, drafts and voice note |
| 4. Paid Claude plan with a scheduled task | Subscription | Yes | The workflow in this guide on a daily schedule |

## 8.1 Reference design for option 3

```
EventBridge (daily cron)
        |
        v
Lambda: fetch mail (Gmail API, read-only + compose scopes)
        |-- filter alerts and promotions
        |-- list existing drafts and recent sent mail
        v
Language model: classify "needs action", rank, write draft text
        |
        +--> Lambda: create drafts (Gmail drafts.create only)
        |
        +--> Amazon Polly: voice note --> S3 --> link or email to the owner
```

Security notes for this design:

- Store OAuth tokens in AWS Secrets Manager and give the Lambda role least-privilege access.
- Never call `messages.send` or `drafts.send`. Gmail's compose scope can also send mail, so the code itself must enforce "drafts only". Keep a unit test that fails if a send call appears.
- Log message IDs and counts only, not email bodies.
- Send a daily failure alert (SNS) if the run does not complete.

# 9. Limitations

- Classification of "needs action" is a judgement call. The owner should skim the full list of skipped senders now and then.
- Gmail search previews can miss the newest message in a thread, so each candidate thread is opened in full.
- Attachments are not added to drafts automatically. The owner attaches the resume before sending.
- Text-to-speech can mispronounce names, which is why phonetic spellings are used in the script.
