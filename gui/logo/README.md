# The hatter logo

`hatter.svg` is the app icon: the gold hat from the README banner, with a
prompt on it. `tray.svg` is the same shape in black for the macOS menu bar,
which tints it to match the bar.

Every icon in `src-tauri/icons` is made from these two:

```sh
cd gui
cargo tauri icon logo/hatter.svg -o /tmp/hatter-icons
cp /tmp/hatter-icons/{32x32,64x64,128x128}.png /tmp/hatter-icons/icon.{png,icns,ico} src-tauri/icons/
cargo tauri icon logo/tray.svg -o /tmp/hatter-tray -p 44
cp /tmp/hatter-tray/44x44.png src-tauri/icons/tray.png
cp logo/hatter.svg ui/logo.svg
```

The `@2x` PNG that `cargo tauri icon` also writes is left out: the repo's
leak check reads that file name as an email address.
