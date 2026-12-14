# Optional native captures

The public test suite uses synthetic conversations. Additional tests run when
the local `SessionTransfer/` directory exists here. They expect a complete set
of versioned capture folders with a `manifest.json`, the native files it lists,
and `expected-messages.json` for the reviewed conversations.

Keep captures local. The tests read them directly from this directory, which
SwiftPM excludes from build products. Git ignores everything here except this file.
