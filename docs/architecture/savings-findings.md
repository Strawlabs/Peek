# Savings findings

**Status:** built 2026-12-26, act and prove included. **Prices read:** 2026-12-26, from Anthropic's [pricing page](https://platform.claude.com/docs/en/about-claude/pricing).

`finops_savings(org, from, to)` answers "where could our Claude API spend be lower?" The **Savings** page shows it, and the Overview shows the largest finding of the last whole month. It replaces the simulated recommendations, whose savings were made up.

## Findings

| Finding | Listed when | Most it can save |
|---|---|---|
| Batch | Any standard-rate token cost | 50% of it, Anthropic's Batch API discount |
| Cache | At least 4,096 uncached input tokens per request, and under 20% of input read from the cache | The cost of the uncached input, less the cache read price |
| Cheaper model | A model priced above Claude Sonnet 5.6, at least 1,000 requests, at most 500 output and 4,096 input tokens each | The difference to the same tokens on Sonnet 5.6 |
| No owner | A key or workspace with no live binding | None claimed. The amount is the report's unattributed spend |

- **Scope:** Messages API, standard tier, token cost. Batch and Priority Tier usage, web search, Claude Code, sessions, seats and other vendors are left out.
- **Owner:** whoever the key or its workspace is bound to today, not during the period, because they are the one who can act.
- **Noise:** an item that saves less than 1% of the period's usage spend is not listed.
- **4,096** is the longest minimum prompt that any current model needs before it caches. The other limits are our own choices.

## How a saving is worked out

Peek splits each key's reported daily cost by token type using Anthropic's price ratios: output is 5 times base input, a 5-minute cache write 1.25, a 1-hour write 2, and a cache read 0.025 to 0.1 depending on the model. The customer's own cost is the base, so a negotiated discount carries through. Models up to 4.6 use an older tokenizer, so moving to Sonnet 5.6 counts 30% more tokens.

## What the figures don't say

- **They are maximums.** Peek sees no prompts and doesn't know what can wait, what repeats, or whether a cheaper model answers well enough.
- **They overlap.** Two findings can apply to the same spend, so they are never added up.
- **Fast mode** can't be batched. Peek doesn't pull the `speed` dimension yet, so fast-mode cost is included.
- **Storing a cache** costs a little, which is not deducted.
- **New models** need a row in `savings_model_price`, in a migration. A model that isn't listed gets no cheaper-model finding and the 0.1 cache read ratio.

## Act and prove

An owner or admin marks a finding as done and gives the date of the change (within the last 90 days). `savings_action` keeps the finding as it was shown. `savings_results` then compares **cost per request** on that key and workspace, Messages API and batches together:

- **Before:** the 30 days before the change. **After:** up to 90 days after it. The day itself is left out, and so are days without both cost and requests.
- **Saved so far** = (cost per request before − after) × requests after. Using Claude less is not a saving.
- **Verdicts:** under 7 days of data after the change is "Too early", and under 7 days before it is "Can't compare". A move of less than 5% is "No clear change" and claims no amount. A dearer key is shown as dearer.
- **No double counting:** changes to one key within 90 days share one comparison, starting at the first. A change dated before a recorded one is refused; undo the later one first.
- Recording and undoing are in the audit trail.

**What it can't tell:** cost per request also moves when the work changes, such as longer documents. If the work moves to another key, the comparison can't follow it. The 7-day, 30-day, 90-day and 5% limits are our own choices.

## Where it sits in the customer lifecycle

1. **Connect (day 1).** A read-only Anthropic key and other vendors' files. *Value:* spend by model, key and workspace, with no gateway or seat list.
2. **Assign owners (day 1–2).** Link keys and workspaces to applications and people. *Value:* who and what the money went to. An agent with its own key can be set up as an application.
3. **Check the money (week 1).** Invoices, plus seats only if the customer pays per seat. *Value:* figures finance can trust.
4. **Findings (week 1).** This page. *Value:* what to change, who should do it and what it can save.
5. **Act and prove (monthly).** Mark a finding as done; Peek shows whether the key got cheaper. *Value:* proof that a change worked, in money.
6. **Go deeper (opt-in).** *Not built:* cost per agent task through a gateway or OpenTelemetry, with the customer's consent.
