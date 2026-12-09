- **Exports no longer freeze on a clip from another file.** Clips of different files no longer share a composition
  track: at each such join AVFoundation lost the new file's first picture, and under load it could stop sending that
  file's frames, so the export repeated one picture to the end and reported success (#733). An export also checks
  every picture it repeats against the source file: a few frames that never decoded finish with a warning naming the
  item, more than the tolerance fail the export.
