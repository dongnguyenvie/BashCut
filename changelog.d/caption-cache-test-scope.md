- **Caption cache tests no longer fail in a parallel run.** Tests that check a caption raster is reused now run on
  their own cache, so font tests clearing the shared cache and other renders evicting from it cannot break them;
  font changes still clear the shared cache the app uses (#731).
