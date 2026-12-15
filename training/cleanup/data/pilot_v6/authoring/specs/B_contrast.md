# Block B-contrast: genuine interjections that must be KEPT (8–50 words)

The speech recognizer writes hesitation sounds as "ah", "Ah.", "uh". Those are removed. But
sometimes "Ah" or "Oh" is a real interjection of realization or surprise that belongs in the
text: "Ah, got it, so the token had expired.", "Ah, that explains why the build broke.",
"Oh, nice, the deploy went through.", "Aha, so that's where the config lives." Write items
where the interjection is clearly meaningful (followed by a realization, understanding or
reaction) and keep it in `target` with normal punctuation ("Ah, I see." / "Oh, okay."). Mix in
items where "Ah" starts the sentence and is followed by a comma and a realization. Also mix
"ahh" or "oh" variants. Do not include hesitation sounds elsewhere. Tag: contrast_interjection.
