# Search worker

Gives every product search tags in English, Hindi, Hinglish, Marathi and Tamil, so a shopper typing "laal saadi",
"कुर्ता" or "புடவை" finds the right things.

How it fits together:

- When a product is added or changed, the database puts a job in a queue (`search_tag_jobs`) and gives the product
  tags from its built-in dictionary straight away, so search works before this worker has run.
- This worker takes jobs from the queue one at a time (ops' "Generate with AI" requests first), asks a local AI model (Ollama) for
  richer tags, and saves them for review. AI tags are not used by search until a person approves them in Console
  (Search > Review tags); the dictionary's tags stay alongside them. Tags that name a different kind of item than the
  product is (a small model once put "shirt" on a saree in Tamil) lose that word before review, and AI tags that add
  nothing new are not sent to review at all.
- If the AI is down, or its answer is cut off or isn't JSON, the job records the error and is tried again a few
  minutes later; after three failures it is marked failed and shows in Console with the error. The product keeps its
  dictionary tags meanwhile. If the queue itself can't be reached, the worker waits a little longer each time (up to a
  minute) and carries on.
- Tags ops set by hand in Console are never overwritten, except when ops ask for that product to be retagged.
- Meaning search: when no tagging job is waiting, the worker embeds products whose text changed and new search phrases
  with `bge-m3` (Ollama `/api/embed`, 1024 numbers each). The next time someone searches a phrase it has embedded,
  products close in meaning join the keyword results. There is never a model call while a shopper waits: a phrase
  seen for the first time is keyword-only.

## Run it on your computer

You need Node 20 or newer and [Ollama](https://ollama.com) with the model:

```
ollama pull gemma3:4b
ollama pull bge-m3
npm run dev:api                    # the local backend, if it isn't running already
npm run search:worker -- --once    # tag everything waiting, then stop
```

With the local backend (a `localhost`, `127.0.0.1` or `127.0.0.2` URL, or the `--local` flag) no key is needed.
Without `--once` it keeps running and checks the queue every 30 seconds.

## Run it in production

Use any always-on box with Ollama on it (a small cloud VM with 8 GB of RAM is enough for `gemma3:4b`; a GPU makes it
about ten times faster). Nothing connects to the worker: it only calls out, to Supabase and to Ollama on the same box.

1. Install Node 20+ and Ollama, then `ollama pull gemma3:4b` and `ollama pull bge-m3`.
2. Copy this repo (or just `search-worker/worker.mjs`, which has no dependencies) onto the box.
3. Set the environment:
   - `SUPABASE_URL`: the project URL, for example `https://xyz.supabase.co`
   - `SUPABASE_SERVICE_ROLE_KEY`: the service key. It can read and change everything, so keep it only on this box,
     in an environment file readable by the worker's user. The worker never prints it.
   - Optional: `OLLAMA_URL` (default `http://localhost:11434`), `OLLAMA_MODEL` (default `gemma3:4b`),
     `OLLAMA_EMBED_MODEL` (default `bge-m3`; empty turns meaning search off), `SEARCH_WORKER_POLL_SECONDS`
     (default 30). Changing the embedding model re-embeds everything.
4. Run `node search-worker/worker.mjs` (without `--once`) as a service that runs all the time and restarts on failure
   (systemd, pm2 or Docker). It must keep running: the nightly retag and every new or changed product only queue
   jobs, and nothing tags them until the worker picks them up.

It prints one line per product (its id and quoted title, how many AI tags, or the error) and never logs keys.

## The nightly batch

Every night at 02:30 IST, Supabase's cron (migration 135, `_search_retag_all`) queues the whole live catalogue for
the AI, except products tagged by hand and products whose AI tags were approved and that haven't changed since. The
running worker then works through it; on a CPU-only box each product takes about 30 to 60 seconds, so a few thousand
products take a night. AI tags that add nothing new skip review. Ops can also start a batch at any time from Console
(`ops_retag` with no product).
