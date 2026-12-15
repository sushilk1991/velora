# Block F: Hinglish and romanization (8–80 words)

Indian speakers mix Hindi and English. The seed names one subtype:
- `latin_hinglish` (romanize=false): Hindi+English mix written in Latin script by the
  recognizer ("haan so basically kal tak deploy kar dena, aur tests bhi run kar lena").
  Target: same words and script, cleaned punctuation/capitalization, fillers removed,
  numbers per rule 5. Never translate.
- `devanagari_mixed` (romanize=false): an English dictation where the recognizer wrote some
  words or a short phrase in Devanagari (Hindi words, or even English words spelled in
  Devanagari like "इंपोर्ट"), and sometimes "आ" as a hesitation sound. Target: keep the
  Devanagari words in Devanagari exactly (do NOT transliterate or translate them), remove
  only the hesitation "आ"/"अ" sounds, clean the English normally.
- `romanize` (romanize=true): mostly Devanagari dictation (Hindi or Hinglish written in
  Devanagari, possibly with English words in Latin). Target: word-by-word transliteration into
  natural Latin-script Hinglish (मुझे -> mujhe, कल -> kal), English words written as normal
  English ("डिप्लॉय" -> deploy), punctuation cleaned, hesitations (आ) removed, numbers per
  rule 5. Never translate into English, never conjugate or correct the Hindi.
Use natural everyday and work content. Write the subtype in `tags`.
