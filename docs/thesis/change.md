# Changes to Integrate

## Metrics Naming

KEEP ALL MAPE REFERENCES AS IS NO NEED TO RENAME THEM, ALSO KEEP THE NAME FOR WAPE AS WAPE

| Context | Old name | New name |
|---------|----------|----------|
| Contention — per-experiment metric reported by `report_error.py --metric all` | MAPE | Average relative change |
| Contention — aggregate | Average MAPE | Average relative change |
| Overhead — `δP = ΔP / P̅_before` | relative | Fractional overhead |
| Overhead — `ΔP = P̅_after − P̅_before` | diff | Power difference |
| Contention — `ΔC = C̅_after − C̅_before` | diff | Power difference |
| Contention — `|ΔC| / C̅_before × 100` | relative_change | Absolute relative change |
| Validation — `(consumption − consumer_consumption) / consumption × 100` | relative_error | Signed error |
| Validation — `robust_mean(|E|)` | MAPE | Mean absolute percentage error |
| Validation — weighted sum ratio | WAPE | Weighted absolute percentage error |

The raw result files (`docs/thesis/contention/v_test/start_error`, `stop_error`, `docs/thesis/contention/v1/start_error`, `stop_error`)
print MAPE in their output; these are the source files used by the integrator and should be regenerated with the corrected label,
or the label should be understood as "average relative change" when quoting in the thesis body.

## Document Integration

### `docs/thesis/framework.md`

1. **Validation section (line 245–253)**: Replace with content from `docs/thesis/validation.md`. Key differences:
   - MAPE values corrected from 3685.81%/7089.41% → 9.10%/10.14% (favourable config)
   - Add unfavourable config table (17.45%/18.53%)
   - Add observer pinning subsection
   - Add WAPE alongside MAPE
   - Add core vs host reference domain rationale
   - Remove unit-mismatch footnote (no longer applicable)
   - Update figure references/captions
   - Remove "Notes" bullet about MAPE values being unexpectedly large (line 324)

2. **Validation mention in overview (line 3)**: Update to reference corrected values.

### `docs/thesis/plotting.md`

Add a part for it under experimental setup make it general do not scope it per experiment

### `docs/thesis/metric.md`

Add a part for it under experimental setup make it general do not scope it per experiment, I just need 
an explanation of what the metrics mean so that the reader can reason about results

## Other Pending Fixes

- **`docs/thesis/framework.md` line 248**: "The baseline is computed as an IQR-based robust mean" —
validation now uses arithmetic means for overhead/contention; robust mean is validation-only.
- **Figure numbering**: `docs/thesis/validation.md` uses figures 14–17 which may conflict with existing
figures in `docs/thesis/framework.md` (14–15). Reconcile after merge.
