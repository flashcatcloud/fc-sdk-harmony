# Changelog

## Unreleased

- New package. Records the app's screens as wireframes (boxes and texts, no
  screenshots) together with taps, and uploads them as Session Replay segments
  of the current RUM session and view. Needs RUM.
- Text privacy levels: `MASK_ALL` (default), `MASK_ALL_INPUTS`,
  `MASK_SENSITIVE_INPUTS`. Password fields are always masked. Images, canvases,
  videos and web views are recorded as placeholders.
- Swipes are not recorded yet: the system reports gestures to an observer only
  from API 19.
