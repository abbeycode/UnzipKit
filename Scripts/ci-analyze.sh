#!/bin/bash
# Make Clang fail the analysis action on a finding, including in the example project.
export TEST_RUNNER_OS_ACTIVITY_MODE=disable
exec xcodebuild -configuration Release analyze "$@" \
    ENABLE_NS_ASSERTIONS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES SWIFT_TREAT_WARNINGS_AS_ERRORS=YES \
    'OTHER_LDFLAGS=$(inherited) -Xlinker -fatal_warnings' \
    'CLANG_ANALYZER_OTHER_FLAGS=$(inherited) -analyzer-werror'
