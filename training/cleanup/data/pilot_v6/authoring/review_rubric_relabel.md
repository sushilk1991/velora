# Independent review: number-policy relabels

Each item has RAW, OLD target (previously approved) and NEW target (a different model applied only
the number policy, rule 5 of ../specs/common.md, to OLD). DIFF shows removed [-...-] and added {+...+}
words. Check that NEW differs from OLD only by rule-5 number conversions, that every conversion is
correct for what RAW means (value, unit, currency, decimal, time), that no number that rule 5 keeps
as words (small casual counts < 10, "one by one", "one of", ordinals outside dates) was converted,
and that no rule-5 number in OLD was left as words.
Verdicts: `approve` (NEW correct), `edit` (give the full corrected NEW target), `reject` (meaning
of the number is ambiguous or NEW changed something else).
Output ONLY JSON lines, one per item, in order:
{"id": "<id>", "verdict": "approve|edit|reject", "target": "<full corrected target, only for edit>", "reason": "<15 words max>"}
