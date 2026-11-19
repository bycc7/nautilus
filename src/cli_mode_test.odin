package nautilus

// The exe is built with the Windows GUI subsystem, so launching it from
// Explorer no longer drags a console window along. The cost: a GUI-subsystem
// process starts with no console, and the CLI modes (--self-test and friends)
// would print into nothing. `cli_mode` is the predicate that decides whether
// the process should attach to its parent's console before doing anything.

import "core:testing"

@(test)
cli_mode_recognises_every_console_flag :: proc(t: ^testing.T) {
	flags := []string{
		"--self-test",
		"--load-self-test",
		"--remote-self-test",
		"--dump-tags",
		"--dump-rgba",
	}
	for f in flags {
		testing.expectf(t, cli_mode([]string{"nautilus.exe", f, "x"}),
			"%s must be treated as a console mode", f)
	}
}

@(test)
cli_mode_leaves_the_gui_alone :: proc(t: ^testing.T) {
	// No arguments: double-clicked from Explorer, which is the case the
	// console window was bothering.
	testing.expectf(t, !cli_mode([]string{"nautilus.exe"}),
		"a bare launch must stay a GUI launch")
	// A file to open is still a GUI launch.
	testing.expectf(t, !cli_mode([]string{"nautilus.exe", "C:/study/a.dcm"}),
		"opening a file must stay a GUI launch")
	// An unknown flag is not a console mode either.
	testing.expectf(t, !cli_mode([]string{"nautilus.exe", "--nope"}),
		"an unknown flag must not attach a console")
}
