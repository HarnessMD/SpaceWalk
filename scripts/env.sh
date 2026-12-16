# Source this before building. Sets SWIFT and SWIFT_FLAGS.
# With full Xcode, plain `swift` works. With only the Command Line Tools, the Testing framework
# is installed but not on the default search path, and its Foundation overlay has no module
# files, so both need flags.
SWIFT=swift
SWIFT_FLAGS=()
if [[ "$(xcode-select -p 2>/dev/null)" == */CommandLineTools ]]; then
  FW="$(xcode-select -p)/Library/Developer/Frameworks"
  SWIFT_FLAGS=(-Xswiftc "-F$FW" -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays
               -Xlinker "-F$FW" -Xlinker -rpath -Xlinker "$FW")
fi
