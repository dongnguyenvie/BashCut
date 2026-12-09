- **`transcript cut` removes heard words in one undo step.** Pick words by index or id from
  `transcript words --heard`; neighboring words and the short pause between them go as one range, ranges get a few
  frames of padding that never reach a kept word, and linked sound is cut with its picture through each clip's trim
  and speed. `--dry-run` returns the same ranges without editing; it also runs headless.
