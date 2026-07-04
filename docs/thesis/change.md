# Checklist of Integration Tasks

- [x] **Overview Updates**
  - [x] In `framework.md`, update the validation results mentioned in the opening paragraph (line 3) to reflect the corrected values (MAPE: 9.10% / 10.14%, WAPE: 10.37% / 11.46%).

- [x] **Experimental Setup Sections**
  - [x] Under `## Improving Results`, update the baseline description to clarify that robust mean computation (IQR and Tukey's fences) is validation-only, while overhead and contention rely on arithmetic means.
  - [x] Add a `## Metrics` section explaining the key metrics (Power difference, Fractional overhead, Absolute relative change, Signed error, MAPE, WAPE) generally to help the reader reason about the results. Keep it general and not scoped per experiment. Keep MAPE references as MAPE and WAPE references as WAPE.
  - [x] Add a `## Plotting Conventions` section explaining aggregated vs. individual plots in a general, non-experiment-scoped way.

- [x] **Validation Section Integration**
  - [x] Replace the old Validation section (lines 245–253 in `framework.md`) with the contents from `validation.md`.
  - [x] Ensure that core-level reference domain vs. host-level reference domain is explained.
  - [x] Include the observer pinning optimization details and explanation.
  - [x] Include the unfavourable configuration results table and explanation.
  - [x] Remove the obsolete unit-mismatch footnote and its reference.
  - [x] Keep MAPE/WAPE references as-is (no renaming to full words).

- [x] **Figures and Tables Lists Reconciliation**
  - [x] Update figure captions and numbering in the List of Figures (Figures 14–17).
  - [x] Add Table 8 (Aggregation Summary) to the List of Tables.

- [x] **Notes and Cleanup**
  - [x] Remove the resolved "Validation MAPE values are unexpectedly large" bullet point from the `# Notes` section in `framework.md`.
