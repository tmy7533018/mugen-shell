pragma Singleton
import QtQuick

QtObject {
    // Every shell process re-reads these on change, and one hitting a truncate would clobber it.
    function atomicWriteArgv(dir, file) {
        return ["bash", "-c",
                // $$ in the scratch name keeps two concurrent savers apart.
                "umask 077 && mkdir -p \"$1\" && [ -n \"$MUGEN_JSON\" ] && tmp=\"$2.$$.tmp\" && trap 'rm -f \"$tmp\"' EXIT"
                + " && printf '%s\\n' \"$MUGEN_JSON\" > \"$tmp\" && mv \"$tmp\" \"$2\"",
                "bash", dir, file]
    }

    // Not argv: /proc/<pid>/cmdline is world-readable and environ is not.
    function atomicWriteEnv(json) {
        return { "MUGEN_JSON": json }
    }
}
