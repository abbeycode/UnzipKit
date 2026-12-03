* Fixed concurrent access to the same ZIP from multiple `UZKArchive` instances. Readers can work together, and writers wait for other reads and writes to finish. ([#103](https://github.com/abbeycode/UnzipKit/issues/103))
* Preserved ZIP64 archive comments across edits and appends, including on archives with more than 65,535 entries.
