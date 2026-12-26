# Third-party notices

DataArm's own code is under the [MIT licence](LICENSE). It uses the work below, which keeps its own licence.

## In this repository

| Work | Licence | Text |
|---|---|---|
| [Inter](https://github.com/rsms/inter) font | SIL Open Font License 1.1 | `dev/fonts/Inter-OFL.txt` |
| [JetBrains Mono](https://github.com/JetBrains/JetBrainsMono) font | SIL Open Font License 1.1 | `dev/fonts/JetBrainsMono-OFL.txt` |

Both licences are copied into the built app next to the fonts.

## Downloaded when you build

| Package | Licence |
|---|---|
| [vapor/mysql-nio](https://github.com/vapor/mysql-nio) | MIT |
| [apple/swift-algorithms](https://github.com/apple/swift-algorithms) | Apache 2.0 with Runtime Library Exception |
| [apple/swift-asn1](https://github.com/apple/swift-asn1) | Apache 2.0 |
| [apple/swift-atomics](https://github.com/apple/swift-atomics) | Apache 2.0 with Runtime Library Exception |
| [apple/swift-collections](https://github.com/apple/swift-collections) | Apache 2.0 with Runtime Library Exception |
| [apple/swift-crypto](https://github.com/apple/swift-crypto) | Apache 2.0 |
| [apple/swift-log](https://github.com/apple/swift-log) | Apache 2.0 |
| [apple/swift-nio](https://github.com/apple/swift-nio) | Apache 2.0 |
| [apple/swift-nio-ssl](https://github.com/apple/swift-nio-ssl) | Apache 2.0 |
| [apple/swift-numerics](https://github.com/apple/swift-numerics) | Apache 2.0 with Runtime Library Exception |
| [apple/swift-system](https://github.com/apple/swift-system) | Apache 2.0 with Runtime Library Exception |

Each package's licence and notice files are in `.build/checkouts/<package>` after a build. If you hand out a built app,
include them.
