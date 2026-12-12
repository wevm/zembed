# Changelog

Each release lists its changes, newest first, with the commits that made them. The version in `build.zig.zon` carries `-dev` between releases.

## Unreleased

- Added the JavaScript engine, its cell, and their verification suites.
- Removed quickjs-ng. jsdiff and jsmod check the engine against its frozen output, and jsfuzz is gone.
