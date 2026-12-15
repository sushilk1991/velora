# Block RG: spoken ranges keep both endpoints (8-60 words)

Purpose: a spoken range or a pair of numbers keeps BOTH endpoints. Never collapse "twenty thirty
people" into "2030" or into a single number. Rule 5 still applies; these rules add to it.

- Both endpoints take the same form. If either endpoint needs digits under rule 5 (a count of 10
  or more, a clock time, money, a percentage, a unit, a version, a date), write both as digits:
  "five to ten minutes" -> "5 to 10 minutes"; "between three and four pm" -> "between 3 and 4 PM";
  "ten to fifteen percent" -> "10 to 15%"; "five to ten dollars" -> "$5 to $10"; "two to three
  gigs" -> "2 to 3 GB".
- If both endpoints are casual small counts below 10 with no unit that needs digits, keep words:
  "two or three days", "three to four agents".
- Keep the spoken connective ("to", "and", "or", "between ... and", "from ... to"). When two
  numbers are said back to back with no connective ("twenty thirty people", "fifty sixty
  rupees"), write both joined by an en dash: "20–30 people", "₹50–60".
- Clock times: "from ten to eleven am" is a range (10 to 11 AM); "meet at ten to eleven" is a
  time (10:50). Only use either when the raw makes it unambiguous.

Use the subtype given in the seed (`range`):
- `count_range`: counts where an endpoint is 10 or more.
- `small_words`: both endpoints small casual counts, kept as words.
- `time_range`: clock-time ranges, plus one or two unambiguous "ten to eleven"-style times.
- `money_percent_unit`: money, percentages, sizes, durations with units.
- `juxtaposed_pair`: two numbers said back to back with no connective.
- `year_contrast`: the context clearly means a year ("by twenty thirty", "the twenty thirty
  roadmap", "back in twenty nineteen"), so the target writes the year (2030). Make the year
  reading unambiguous; put a real range elsewhere in the same item when it fits.

Raw spells numbers out. Target applies these rules and normal cleanup, nothing else.
Tags: the range subtype plus any others you used.
