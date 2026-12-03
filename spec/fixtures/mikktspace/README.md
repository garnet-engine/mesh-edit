# MikkTSpace reference fixtures

`*.in` are tangent-space inputs and `*.out` the tangents produced by the
reference `mikktspace.c` (Morten S. Mikkelsen, 2011; the upstream file
with SHA-256 `de87e74107df766ce68108801262bd8d53899414236b59810509a8fc2a51e288` from github.com/mmikk/MikkTSpace) through
`harness.c`, which reads an `.in` file on stdin and prints `x y z sign` per
corner.

Input format: face count, face sizes, then one line per corner with
position xyz, normal xyz and texcoord uv, printed as Float32 with nine
significant digits so both implementations read identical values.

To regenerate (from the shard root, with `mikktspace.c` and `mikktspace.h`
next to `harness.c`):

```sh
crystal run spec/fixtures/mikktspace/generate.cr -- spec/fixtures/mikktspace
cc -O2 -ffp-contract=off -o mikkref spec/fixtures/mikktspace/harness.c mikktspace.c -lm
for f in spec/fixtures/mikktspace/*.in; do ./mikkref < "$f" > "${f%.in}.out"; done
```

`-ffp-contract=off` keeps the C compiler from fusing multiply-adds, which
Crystal does not do either.
