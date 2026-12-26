# CLAUDE.md

@AGENTS.md

## Claude Code

- `AGENTS.md` above has the project's rules. Add shared rules there, and only
  notes specific to Claude Code here.
- Full image builds and QEMU runs are long. Start them in the background and
  read the log file.
- `Kernel/Source/Compat/Linux/Syscall_LinuxCompat.c` and
  `Kernel/Source/Core/Process/ProcessManager_Create.c` are thousands of lines
  long. Search first, then read the part you need.
