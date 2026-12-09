- **Failures stay in the system log in every build.** Errors (a failed export, import, open or save) now go to
  Console under subsystem `app.bashcut` with a category and item, even in Release; paths and user text are private.
  See CONTRIBUTING for the `log show` commands.
