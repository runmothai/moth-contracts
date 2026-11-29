// script/merkle-vector.mjs: builds the shared Merkle test vector for MothHolderClaims. The contract's tests and Moth's
// own tree builder both read the file it writes, so the two must agree byte for byte.
//
//   npm install viem
//   node script/merkle-vector.mjs            writes test/fixtures/holder-claims-vector.json
//   node script/merkle-vector.mjs --check    exits 1 if the file on disk differs from a fresh build
//
// Leaf: keccak256(bytes.concat(keccak256(abi.encode(address wallet, uint256 cumulativeMicros)))), OpenZeppelin's
// StandardMerkleTree leaf. Node: keccak256(abi.encodePacked(min(a, b), max(a, b))), the sorted pair. Layout: leaves
// sorted by leaf hash ascending; each level pairs nodes left to right; an odd last node is carried up unchanged; a
// one-leaf tree's root is the leaf. The layout is not OpenZeppelin's, only the leaf encoding is.
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { encodeAbiParameters, encodePacked, getAddress, keccak256 } from "viem";

const here = path.dirname(fileURLToPath(import.meta.url));

export function leaf(wallet, cumulative) {
  return keccak256(keccak256(encodeAbiParameters([{ type: "address" }, { type: "uint256" }], [wallet, cumulative])));
}

export function node(a, b) {
  const [lo, hi] = BigInt(a) <= BigInt(b) ? [a, b] : [b, a];
  return keccak256(encodePacked(["bytes32", "bytes32"], [lo, hi]));
}

/** Builds the tree and returns its root and each leaf's proof, keyed by leaf. */
export function buildTree(leaves) {
  let level = [...leaves].sort((a, b) => (BigInt(a) < BigInt(b) ? -1 : BigInt(a) > BigInt(b) ? 1 : 0));
  // members[i] lists the leaves under level[i]; a proof gains the sibling of each node it passes through.
  let members = level.map((l) => [l]);
  const proofs = new Map(level.map((l) => [l, []]));
  while (level.length > 1) {
    const next = [], nextMembers = [];
    for (let i = 0; i < level.length; i += 2) {
      if (i + 1 === level.length) { next.push(level[i]); nextMembers.push(members[i]); continue; }
      for (const m of members[i]) proofs.get(m).push(level[i + 1]);
      for (const m of members[i + 1]) proofs.get(m).push(level[i]);
      next.push(node(level[i], level[i + 1]));
      nextMembers.push([...members[i], ...members[i + 1]]);
    }
    level = next; members = nextMembers;
  }
  return { root: level[0], proofs };
}

function vector(entries) {
  const withLeaves = entries.map(([w, c]) => ({ wallet: getAddress(w), cumulative: BigInt(c), leaf: leaf(getAddress(w), BigInt(c)) }));
  const { root, proofs } = buildTree(withLeaves.map((e) => e.leaf));
  return {
    root,
    entries: withLeaves.map((e) => ({ wallet: e.wallet, cumulative: e.cumulative.toString(), leaf: e.leaf, proof: proofs.get(e.leaf) })),
  };
}

// Three wallets: A's 5 USDG is the amount the raised-root test starts from. `wide` adds two more, so an odd node is
// carried up on two levels and a layout mistake cannot hide.
const main = vector([
  ["0xA11CE00000000000000000000000000000000001", 5_000_000n],
  ["0xB0B0000000000000000000000000000000000002", 12_340_000n],
  ["0xCA70000000000000000000000000000000000003", 250_000_000n],
]);
const wide = vector([
  ["0xA11CE00000000000000000000000000000000001", 5_000_000n],
  ["0xB0B0000000000000000000000000000000000002", 12_340_000n],
  ["0xCA70000000000000000000000000000000000003", 250_000_000n],
  ["0xD00D000000000000000000000000000000000004", 1n],
  ["0xE1F0000000000000000000000000000000000005", 999_999_999_999n],
]);
const out = {
  note: "Shared Merkle test vector for MothHolderClaims. Built by contracts/script/merkle-vector.mjs; read by contracts/test/MothHolderClaims.t.sol and the API's tree test. Amounts are USDG micros (6 decimals), as decimal strings.",
  leaf: "keccak256(bytes.concat(keccak256(abi.encode(address wallet, uint256 cumulativeMicros))))",
  node: "keccak256(abi.encodePacked(min(a, b), max(a, b)))",
  layout: "leaves sorted by leaf hash ascending; each level pairs nodes left to right; an odd last node is carried up unchanged; a one-leaf tree's root is the leaf",
  root: main.root,
  cumulativeTotal: main.entries.reduce((s, e) => s + BigInt(e.cumulative), 0n).toString(),
  entries: main.entries,
  wide: { root: wide.root, entries: wide.entries },
};
const file = path.join(here, "../test/fixtures/holder-claims-vector.json");
const text = JSON.stringify(out, null, 2) + "\n";
if (process.argv.includes("--check")) {
  const same = readFileSync(file, "utf8") === text;
  console.log(same ? "vector up to date" : "vector differs from a fresh build");
  process.exit(same ? 0 : 1);
}
mkdirSync(path.dirname(file), { recursive: true });
writeFileSync(file, text);
console.log("wrote", path.relative(process.cwd(), file), "root", out.root);
