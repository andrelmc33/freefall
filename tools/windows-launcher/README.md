# Windows launcher

The Start menu entry the MSI installs (`freefall.cmd`) only plans tasks. This
launcher asks which app and which task, and runs `freefall-windows` in
Background mode bound to that app (`--mode background --private APP`), so it
acts, but only inside the app you picked.

```
pwsh tools/windows-launcher/Install-Launcher.ps1 -Root C:\path\to\Freefall
```

`-Root` is a folder with `bin\freefall-windows.exe` and
`brain\python\python.exe` (a local build laid out like the MSI). The script
copies the launcher there and makes a "Freefall (agir)" shortcut on the
Desktop and in the Start menu for the current user.

What it does on each task:

- Picks a free loopback port from 8765, so it never collides with the brain
  of another Freefall (the Start menu entry's brain serves only its owner).
- Brings the app's topmost window to the front, because Background mode
  refuses a click on a point another window covers, then returns to the
  window that was in front. `-NoFocus` turns that off.
- Passes `--seconds 180` (the client's default is 30) and never `--yes`: the
  client's consent question is the user's to answer.
- Passes `--confirm ask` when acting: a confirmation the brain asks for is
  shown in the launcher's window, which comes to the front with a beep, and
  only the two digits the question shows allow it. Anything else, or no
  answer in time, refuses and the task stops, as before. The recipients
  question (first run, or when they change) beeps without taking the focus:
  Enter alone accepts that one.

Interactive commands: `:app`, `:plano` (act / only plan), `:sair`. One-shot
use: `Freefall-Launcher.cmd -App notepad -Task "..."` exits with the client's
status. `-ListApps` prints what can be picked.

Keep `Freefall-Launcher.ps1` UTF-8 with a BOM (Windows PowerShell 5.1).
