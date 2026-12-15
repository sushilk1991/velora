"""Turn authored (raw, target) items into production-contract candidate rows.

- Adds Qwen3-ASR surface artifacts the target already omits: hesitation tokens
  (ah/aa/uh/um, standalone "Ah.", Devanagari filler) and mid-sentence segment
  periods. Deterministic per item (seeded by item id).
- Renders the exact production student request through the engine source
  (run_gate -> build_native_context -> _student_user) with synthetic vocabulary
  and caution words, default-mode apps or smart Terminal.
- Emits candidate rows (status "generated") plus automated review hints.
usage: assemble.py AUTHOR_OUT_DIR SEEDS_DIR OUT.jsonl
"""
import glob, hashlib, json, os, random, re, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import render_ctx
sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from cleanup import render_messages

OUT_DIR, SEEDS_DIR, OUT = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
SPEC = {"A": "A", "B": "B", "BC": "B_contrast", "C": "C", "D": "D", "F": "F", "N": "N", "K": "K", "AC": "AC", "RG": "RG"}

# Synthetic vocabulary pool: public tech terms + invented names/products. Owner
# dictionary terms are excluded at build time (see exclusion below).
POOL = """Kubernetes Postgres Supabase Vercel Netlify Cloudflare Grafana Prometheus Sentry Datadog PagerDuty Terraform
Ansible Jenkins CircleCI Buildkite GitLab Bitbucket Jira Confluence Linear Notion Airtable Zapier Retool Metabase
Snowflake BigQuery Redshift Databricks dbt Airflow Dagster Kafka RabbitMQ Redis Memcached Elasticsearch OpenSearch
MongoDB DynamoDB Firestore Prisma Drizzle Hasura GraphQL tRPC FastAPI Django Flask Rails Laravel Phoenix NestJS
Next.js Nuxt SvelteKit Remix Astro Vite Webpack esbuild Turborepo pnpm Bun Deno TypeScript Kotlin SwiftUI Jetpack
Flutter Expo TestFlight Xcode Fastlane Firebase Crashlytics Amplitude Mixpanel PostHog Segment Braze Intercom Zendesk
Freshdesk HubSpot Salesforce Pipedrive Stripe Razorpay Paddle Chargebee Plaid Twilio SendGrid Mailgun Postmark
Resend Figma Framer Webflow Canva Loom Miro Calendly Cal.com Shopify WooCommerce Algolia Typesense Pinecone Weaviate
pgvector LangChain LlamaIndex Ollama vLLM llama.cpp MLX Whisper Hugging Face OpenRouter Anthropic Gemini Mistral
Qdrant Celery Sidekiq Nginx Caddy Traefik Envoy Istio Helm ArgoCD Flux Pulumi OpenTelemetry Jaeger Loki Tempo
Playwright Cypress Puppeteer Selenium Jest Vitest pytest RSpec Storybook Chromatic Tailwind shadcn Radix MUI
Ritika Aarav Ishaan Meghna Kabir Ananya Devansh Tanvi Nikhil Pooja Rohan Sneha Arjun Kavya Vikrant Neha Harsh Diya
Varun Ira Kunal Shreya Manav Aditi Yash Riya Omkar Bhavna Tejas Mira Karthik Lavanya Farhan Zoya Imran Sana Jaspreet
Gurleen Abhay Nandini Pranav Swati Vikram Leena Marcus Elena Tomasz Priya Chen Wei Haruto Sofia Lucas Amara Kofi
Fenwick Quillby Brightpath Larkspur Nimbusly Tessellate Orbitly Cobaltline Fernhook Halcyon Pebblestack Driftwood
Lumenly Corvid Saffron Tidewater Kestrel Marlowe Ironbark Bluefinch Granite Juniper Sparrowhawk Wrenfield
OKR SLA SLO MRR ARR CAC LTV NPS CSAT DAU WAU MAU p95 p99 TTFB LCP CLS INP SSO SAML OIDC JWT CORS CSP WAF CDN""".split()
SOFT = [("jason", "JSON"), ("get hub", "GitHub"), ("cooper netties", "Kubernetes"), ("post gress", "Postgres"),
        ("next yes", "Next.js"), ("figure", "Figma"), ("strip", "Stripe"), ("radius", "Redis"), ("sentry", "Sentry"),
        ("versal", "Vercel"), ("super base", "Supabase"), ("graph ana", "Grafana"), ("linear", "Linear"),
        ("notion", "Notion"), ("air flow", "Airflow"), ("data dog", "Datadog"), ("terra form", "Terraform"),
        ("my sequel", "MySQL"), ("engine x", "Nginx"), ("whisper", "Whisper"), ("play right", "Playwright"),
        ("tail wind", "Tailwind"), ("pine cone", "Pinecone"), ("hug face", "Hugging Face")]

EXCLUDE = set()
excl_path = os.environ.get("V6_VOCAB_EXCLUDE")  # owner terms file (local only, never written out)
if excl_path and Path(excl_path).exists():
    EXCLUDE = {t.casefold() for t in json.loads(Path(excl_path).read_text())}
POOL = [t for t in POOL if t.casefold() not in EXCLUDE]
SOFT = [p for p in SOFT if p[1].casefold() not in EXCLUDE and p[0].casefold() not in EXCLUDE]

LOWER_OK = set("the so and we can if then also please okay now this that it you let just but maybe what how why when do "
               "don't check send make go tell give there they our my your is are was were will one first after before "
               "once in on for to with yes no actually basically see".split())
HES_TOKENS = [("ah", 50), ("uh", 18), ("um", 8), ("aa", 7), ("ahh", 4), ("uhh", 3), ("hmm", 3), ("er", 2)]
HES_RE = re.compile(r"(?<![\w'])(ah+|uh+|um+|aa+|hmm+|er|आ|अ)(?![\w'])", re.I)


def pick(rng, pairs):
    total = sum(w for _, w in pairs)
    x = rng.uniform(0, total)
    for v, w in pairs:
        x -= w
        if x <= 0:
            return v
    return pairs[-1][0]


NUMWORD = set("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen "
              "seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred thousand "
              "million billion lakh lakhs crore point oh".split())


def _numw(w):
    return w.lower().strip(".,?!;:") in NUMWORD


def insert_hesitations(rng, text, count, allow_devanagari):
    words = text.split(" ")
    used_dev = False
    for _ in range(count):
        if len(words) < 2:
            break
        kind = rng.choices(["initial", "standalone", "mid"], weights=[35, 25, 40])[0]
        tok = pick(rng, HES_TOKENS)
        if allow_devanagari and not used_dev and rng.random() < 0.25:
            tok, kind, used_dev = "आ", "mid", True
        starts = [i for i in range(len(words)) if i == 0 or re.search(r"[.?!]$", words[i - 1])]
        if kind == "initial" and starts:
            i = rng.choice(starts)
            w = words[i]
            nxt = w[0].lower() + w[1:] if w and w.lower().strip(",.?!") in LOWER_OK else w
            words[i:i + 1] = [tok.capitalize() + ",", nxt]
        elif kind == "standalone" and len(starts) > 1:
            i = rng.choice(starts[1:])
            words[i:i] = [tok.capitalize() + "."]
        else:
            cands = [i for i in range(1, len(words)) if not re.search(r"[.?!,;:]$", words[i - 1])
                     and not (_numw(words[i - 1]) and _numw(words[i]))]
            if not cands:
                continue
            i = rng.choice(cands)
            words[i:i] = [tok + ("," if rng.random() < 0.3 else "")]
    return " ".join(w for w in words if w)


def insert_seams(rng, text, count):
    words = text.split(" ")
    for _ in range(count):
        cands = [i for i in range(3, len(words) - 3)
                 if not re.search(r"[.?!,;:]$", words[i - 1]) and words[i][:1].isalpha() and words[i][:1].islower()
                 and not _numw(words[i - 1]) and not _numw(words[i])]
        if not cands:
            break
        i = rng.choice(cands)
        words[i - 1] = words[i - 1] + "."
        words[i] = words[i][0].upper() + words[i][1:]
    return " ".join(words)


def choose_vocab(rng, raw):
    k = rng.choices([0, rng.randint(5, 30), rng.randint(60, 110)], weights=[25, 35, 40])[0]
    vocab = rng.sample(POOL, min(k, len(POOL)))
    soft = dict(rng.sample(SOFT, rng.randint(1, 6))) if rng.random() < 0.6 else {}
    return vocab, soft


def app_choice(rng, block):
    if block in ("A", "C", "D", "K", "AC") and rng.random() < 0.25:
        return rng.choice(render_ctx.APPS["terminal"])
    return rng.choice(render_ctx.APPS["app"] + render_ctx.APPS["browser"])


def hints(raw, target, block, romanize):
    out = []
    if HES_RE.search(target) and block != "BC":
        out.append("hesitation token left in target")
    if re.search(r"\b(percent|per cent)\b", target, re.I):
        out.append("percent spelled out")
    if re.search(r"\b(ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million)\b", target, re.I):
        out.append("number word >= ten left in target")
    if re.search(r"\b(zero|one|two|three|four|five|six|seven|eight|nine)\s+(point|dollars?|rupees?|pm|am|gb|mb|ms)\b", target, re.I):
        out.append("number with unit/decimal left as words")
    clean_raw = HES_RE.sub(" ", raw)
    rw, tw = len(clean_raw.split()), len(target.split())
    if not romanize and rw and (tw / rw < 0.6 or tw / rw > 1.15):
        out.append(f"length ratio {tw / rw:.2f}")
    # crude drop detector: raw sentences with <50% content-word overlap in target
    tset = {w.lower().strip(".,?!;:\"'") for w in target.split()}
    for s in re.split(r"(?<=[.?!])\s+", clean_raw):
        cw = [w.lower().strip(".,?!;:\"'") for w in s.split() if len(w.strip(".,?!;:\"'")) > 3 and not _numw(w)
              and w.lower().strip(".,?!;:\"'") not in ("dollars", "rupees", "percent", "basically", "actually", "sorry")]
        if len(cw) >= 3 and sum(w in tset for w in cw) / len(cw) < 0.5:
            out.append("possible dropped sentence: " + " ".join(s.split()[:6]) + "...")
            break
    return out


rows = []
for path in sorted(OUT_DIR.glob("*.jsonl")):
    batch = path.stem
    block = batch.split("_")[0]
    if block not in SPEC:
        continue
    seeds = {s["seed"]: s for s in json.load(open(SEEDS_DIR / f"{batch}.json"))}
    for line_no, line in enumerate(open(path)):
        if not line.strip():
            continue
        try:
            item = json.loads(line)
        except json.JSONDecodeError:
            continue
        sid = item.get("seed")
        if sid not in seeds or not isinstance(item.get("raw"), str) or not isinstance(item.get("target"), str):
            continue
        seed = seeds[sid]
        rng = random.Random(int(hashlib.sha256(("v6:" + sid).encode()).hexdigest(), 16))
        raw, target = " ".join(item["raw"].split()), item["target"].strip()
        romanize = block == "F" and seed.get("subtype") == "romanize"
        n_words = len(raw.split())
        if block in ("A", "K", "AC"):
            raw = insert_seams(rng, raw, rng.choices([0, 1, 2], weights=[45, 40, 15])[0])
            n = rng.choices([0, 1, 2, 3, 4], weights=[30, 25, 20, 15, 10])[0] + (1 if n_words > 200 and rng.random() < .5 else 0)
            raw = insert_hesitations(rng, raw, n, allow_devanagari=rng.random() < 0.08)
        elif block == "B":
            raw = insert_hesitations(rng, raw, rng.choices([1, 2, 3, 4], weights=[35, 35, 20, 10])[0],
                                     allow_devanagari=rng.random() < 0.1)
        elif block in ("C", "D", "N", "RG"):
            if rng.random() < (0.3 if block == "C" else 0.35):
                raw = insert_hesitations(rng, raw, rng.choice([1, 1, 2]), allow_devanagari=False)
        elif block == "F" and not romanize and seed.get("subtype") == "latin_hinglish" and rng.random() < 0.4:
            raw = insert_hesitations(rng, raw, rng.choice([1, 2]), allow_devanagari=False)
        vocab, soft = choose_vocab(rng, raw)
        language = "auto" if (block == "F" or rng.random() < 0.75) else "en"
        rendered = None
        for attempt in range(4):
            bundle, app = app_choice(rng, block) if attempt < 3 else render_ctx.APPS["app"][0]
            rendered = render_ctx.render(raw, bundle_id=bundle, app_name=app, language=language,
                                         vocabulary=vocab, soft=soft, romanize_output=romanize)
            if rendered is not None and rendered[1]["mode"] in ("default", "terminal") and rendered[1]["romanize"] == romanize:
                break
            rendered = None
        if rendered is None:
            continue
        sent, ctx, user, reason = rendered
        row = {"id": f"v6-{sid}", "raw": sent, "target": target, "mode": ctx["mode"], "language": ctx["language"],
               "romanize": ctx["romanize"], "instructions": ctx["instructions"], "vocabulary": ctx["vocabulary"],
               "scenario_group": f"v6-{sid}", "block": block, "tags": item.get("tags", []), "gate_reason": reason,
               "source": {"name": "velora-v6-synthetic", "revision": "20261215", "license": "CC0-1.0"},
               "teacher": {"name": "claude-sonnet-5-5 + v6 ASR-surface augmentation", "revision": "2026-12-15"},
               "visibility": "public", "quality_review": {"status": "generated", "reviewer": "pending"},
               "hints": hints(sent, target, block, romanize)}
        assert render_messages(row)[1]["content"] == user, sid
        rows.append(row)
OUT.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))
import collections
print(len(rows), collections.Counter(r["block"] for r in rows), collections.Counter(r["mode"] for r in rows))
print("rows with hints", sum(bool(r["hints"]) for r in rows), collections.Counter(h.split(":")[0] for r in rows for h in r["hints"]).most_common())
