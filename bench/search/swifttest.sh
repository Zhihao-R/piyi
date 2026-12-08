#!/bin/sh
# swift test with only the Command Line Tools installed: point the compiler and loader at Swift Testing, which lives outside the default search paths there
D=/Library/Developer/CommandLineTools/Library/Developer
exec swift test -Xswiftc -F -Xswiftc $D/Frameworks -Xlinker -F -Xlinker $D/Frameworks \
  -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib "$@"
