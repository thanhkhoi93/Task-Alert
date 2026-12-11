# Task Alert

A small Windows desktop app that reminds you about tasks so you don't forget them.
When a reminder is due, a **flashing red popup** appears in the bottom-right corner of the screen
and stays there until you deal with it.

Built with plain PowerShell + WPF — no install, no dependencies.

## Requirements

- Windows 10 / 11
- Windows PowerShell 5.1 (built into Windows)

## Run

**First time:** double-click **`Chay TaskAlert.bat`**.

The app then creates a **`Task Alert`** shortcut (next to the script and in the Start menu).
From then on open the app with that shortcut, or type *Task Alert* in Start —
it starts with **no console window**.

The app lives in the system tray. Press **Ctrl+Alt+T** anywhere to bring it up.
Tick **Start with Windows** in the app to launch it automatically at sign-in.

> Don't open `TaskAlert.ps1` directly — that only opens it in an editor.
> Shortcuts are recreated on every start, so moving the folder is fine: run the `.bat` once from the new place.

## Features

- **Tasks** with name, details, deadline and project
- **Deadline picker** limited to working days (Sat/Sun disabled) and working hours (08:00–17:00), 24-hour clock
- **Quick deadline buttons**: Today 17:00, Tomorrow, Next Mon, End of week
- **Remind options**: 30 min, 1 h, 2 h, **4 h (default)**, 6 h, 1 day before, or a custom time
- **Flashing red popup** in the bottom-right corner with a sound, plus a second alert at the deadline.
  Buttons: Done / Snooze 5m / Snooze 15m / Got it
- **Repeating reminders** at a fixed time: every workday, every day or every week.
  Done / Got it moves the task on to the next time; right-click → *Stop repeating* ends it
- **Clickable links** in task details
- **Edit a task** to change it and have it alert again
- **Two types** (switch at the top of the form):
  - 🔴 **Work task**: red alert, Mon–Fri, 08:00–17:00, can have a project
  - 🔵 **Personal**: blue alert, any day and any hour (gym, bills, ...), reminds at the time
- **Projects** for work tasks: add, rename and delete them with the ⚙ button
- **Right-click menu** in the task list: edit, duplicate, mark done, snooze, move deadline, set project, delete
- **Quick add** in natural language, then press Enter:
  - `Send report tomorrow 15:00`
  - `#Meeting Sync with team mon 9:30` (`#Name` sets the project)
  - `Call client in 2h`, `Review PR eow`, `Fix bug 12/12 10h`
  - Repeating: `Timesheet daily 16:30`, `Weekly report every fri 15h`, `Check mail hàng ngày 8h30`
  - Personal (blue): `#me Gym daily 18:00`, `#me Đi chợ sat 9h`
  - Every N hours (personal; Repeat → *Every ... hours*, type 1–12; until 22:00, restarts next day;
    a time missed while the PC was off is skipped quietly): `Uống nước mỗi 2 tiếng từ 8h`, `Stretch every 1h`
  - Vietnamese words work too: `Họp t2 9h30`, `Gửi báo cáo mai 15h`
- **Global hotkey** Ctrl+Alt+T

## Where data is stored

Your tasks are **not** stored next to the code. They are kept in:

```
%APPDATA%\TaskAlert\
  tasks.json        your tasks
  categories.json   your projects
  TaskAlert.ico     icon used by the shortcuts
  error.log         only created if something goes wrong
```

So the repository never contains your personal task list.

## Notes for editing

- `TaskAlert.ps1` must be saved as **UTF-8 with BOM**. Windows PowerShell 5.1 misreads
  special characters (⚙ 🏷 ✓) without it and the app will fail to start.
  Edit it on your machine (VS Code: *Save with Encoding → UTF-8 with BOM*), not in the GitHub web editor.
- `.gitattributes` keeps Windows (CRLF) line endings for `.ps1` and `.bat` files.
