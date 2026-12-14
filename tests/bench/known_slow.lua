local function entry(reason) return { reason = reason } end

return {
  bulk_replace = entry("substitutes and writes every file in one slice after the paced loads: 88 ms at 50 files, 263 ms at 200 (local run)"),
  move_files = entry("renames every file in one slice after the paced loads, and each rename runs filetype detection: 103 ms at 25 files, 413 ms at 100 (local run)"),
  set_findings = entry("rendering the 800-item tool input takes 79-106 ms in one slice (measured with a no-op tool and the same input), and one 49-58 ms slice near the end is not attributed; gap 68 ms at 800 files (local run)"),
  transcript_excise_cut = entry("near the scaling limit: 27-32 ms over base at 400 blocks against a 22-28 ms allowance in two of three local runs; not profiled"),
  bash = entry("near the scaling limit: 55 ms over base at 4000 lines against a 48 ms allowance in the Nix sandbox run, within it in local runs; not profiled"),
  symbols = entry("worse than linear in functions per file: 48 ms at 200, 145 ms at 800 (local run)"),
  rename_symbol = entry("worse than linear in edits: 54 ms at 100, 449 ms at 400 (local run)"),
  format = entry("worse than linear in edits: 40 ms at 100, 236 ms at 400 (local run)"),
}
