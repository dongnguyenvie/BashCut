- **Small fixes from review: a clip's last frame is kept when picking frames from a file, a stale automation socket
  is only removed when nothing listens, the socket folder is always 0700, and clip reverse shares one helper.**
  Other probe errors now leave the socket in place and are reported instead of being treated as stale.
