# RAD project instructions

## General

- Don't update this file unless explicity asked to do so.
- RAD supports Apple Silicon (`arm64`) only. Build, package and test that architecture exclusively; do not add support for other architectures.
- This project is in early development. There is no need for backward compatibility with prior revisions of the software. This remains true as long as this instruction is in this file. When the software is more mature, this instruction will be replaced with an instruction to ensure backward compatibility between software revisions.
- When working on a feature, don't change ancillary items that are not directly related to the feature. If in doubt, ask.
- Don't babble in documents. Only update documents with information that is pertinent to the long term understanding of RAD's architecture and codebase.
- Identify the actual invariant before “fixing” a race. Not every possible ordering is a bug.
- Do not put internal protocol or build-profile terminology or descriptions into the UI or the top README.md.
- When restarting RAD, do not save open designs. Files are autosaved already.
- Do not byline commits with co-authorship claims. Don't talk about it.
- When asked to make a change, make the change in a new temporary workspace, and commit the change to the current branch when done.

## Naming

- Use **Project** internally for a RAD document and its state and lifecycle. Apply this consistently to source filenames, types, data structures, functions, properties, variables, tests, preference keys, and scene/restoration identifiers. Do not introduce interchangeable `Design` names for these concepts.
- Use **Design** in all app-owned UI referring to the same document or CAD artifact, including menus, labels, dialogs, help, accessibility text, progress, status, and errors. Translate internal Project terminology at the UI boundary rather than exposing internal names directly.
- This naming rule does not rename externally owned SDK/API identifiers, externally required file/schema/protocol names, user-authored content, or the ordinary verb “design.” Existing app-owned identifiers and persisted keys are not exceptions. Keep the `.rad` suffix and the top-level `project.json` filename.

## UI

- Don't state with labels or prompts the default/obvious/expected behavior in the UI.
- Keep viewport mouse and keyboard control instructions in the dedicated nonmodal RAD Help window, opened from Help → RAD Help (⌘?). Reuse one help window, keep it out of Project state and session restoration, and support normal native close/reopen behavior. Settings contains configuration rather than the viewport controls guide.
- All RAD branding (application and document icons, the iCloud folder badge and the window header) uses one mark: the smooth union of a larger and a smaller sphere, blended by the polynomial smooth minimum, in `Palette.accent` gold. `Scripts/make-icon.swift` ray-marches it from its SDF, on a dark continuous-corner tile for the application and documents and without the tile for the folder badge; the header draws the flat outline of the same field (`RADMark`). Keep their sphere and blend constants identical. Do not use a cube or letter emblem.
- Let macOS supply `.rad` file icons from the app's document-type registration; never write per-document custom-icon metadata. For the ordinary iCloud RAD folder, apply the custom icon only when Finder's persistent custom-icon flag is absent, preserving existing user icons across launches. Serialize this folder-only AppKit work on the main actor after file coordination, without blocking autosave.

## Design file context

- radsdf Python programs are the only design-construction interface. Do not reintroduce feature-node graph generation, schema fields, validation, or execution. Programs assign their final geometry to `result`.
- Never inline source or design file contents in an agent prompt. This includes attached files, historical source snapshots, and the current model's saved program.
- Send file references and brief metadata instead.
