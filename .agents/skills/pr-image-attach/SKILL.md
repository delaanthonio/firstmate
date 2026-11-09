---
name: pr-image-attach
description: >-
  Load before attaching screenshot images to a pull request description, before building or
  saving a PR body that embeds uploaded images, and before restoring an overwritten PR description.
user-invocable: false
metadata:
  internal: true
---

# pr-image-attach

Firstmate attaches screenshot evidence to PR descriptions because workers and second mates cannot upload images to GitHub from their sandboxes.
This skill is the single owner of that attach flow, worked out across a six-PR batch and kept evergreen.

## When to attach and where images go

- Attach after the PR exists and the screenshots are final, before reporting the PR ready for review.
- Put images in the PR description under a `Screenshots` section, in matrix order, each with a caption, followed by a `NOT CAPTURED` list naming the views deliberately skipped.
- Post images in a comment only on request.

## Gather the images

- Crews save images and a sha256 manifest in the task evidence folder.
- For remote second mate evidence, pull the folder with scp from the second mate host into a scratch directory outside the worktree.
- Copy anything needed out of a worktree before teardown, because teardown deletes the worktree.
- Verify every file's sha256 against the manifest before uploading.

## Attach through the shared automation browser

Route order: the shared automation browser first, the Safari fallback second.

1. Confirm the shared browser (`chrome-devtools-axi`) is signed in to GitHub before starting; only the captain can re-authenticate it.
2. Open the PR, click the edit button, and wait for edit mode to yield the description textarea.
3. Tag the exact description textarea - not the first textarea on the page, which can be the new-comment box - and record its starting text length and its existing `user-attachments/assets` link count as the baseline.
4. For each file, in small batches: build a `File` from base64 bytes, wrap it in a `DataTransfer`, and dispatch a native drop event on the tagged textarea.
   File inputs and synthetic drags do not work.
5. After each drop, require the `user-attachments/assets` link count to increase by exactly one.
   Retry a mismatched drop a bounded number of times, then stop without saving.
6. Collect the uploaded URLs in attachment order.
   Never save unless every earlier step succeeded.

## Safari fallback

When the shared browser is signed out, attach through Safari signed in to the captain's GitHub session, driven with `cua-driver`.

- Click the comment box paperclip so the macOS Choose Files dialog opens.
- The dialog belongs to the separate Open and Save Panel Service process, so target its window, not Safari's.
- Use Go to Folder (Cmd+Shift+G), type the absolute path, and press Enter twice: once to resolve the path, once more on the main panel to upload.
- GitHub drops a `user-attachments` URL into the comment box; post it with `gh pr comment` rather than clicking Comment, then clear the box.
- The screen must be unlocked.

## Build and save the final body

- Replace each image placeholder in the drafted description with the markdown image link for its uploaded URL, in attachment order.
- Remove wording that names Firstmate, the captain, workers, agents, or the stack; PR descriptions must never mention them.
- Collapse excess blank lines, and abort without saving if any earlier step failed, a placeholder has no URL, or the body comes out empty.
- Set the textarea value through the native value setter plus an input event, then click Save and verify the result.

## Verify after saving

- The saved body's `user-attachments` link count equals the number of images.
- No leftover placeholders and no `Failed to upload` markers remain.
- Each image renders at natural width.

## Recovery

If a description is overwritten, restore the exact earlier text from the PR's edit history.
GraphQL `userContentEdits` holds the full text of each version.

## Known failure modes

- Upload limit: GitHub stops accepting attachments after many files in one session; resume in a later batch or session.
- Silent upload failure: a `Failed to upload` comment appears as text in the editor instead of an attachment link.
- Draft restore: GitHub restores an older local draft over the edited description; re-apply the final body.
- Edit box not opening: the edit click does not yield the description textarea; re-open the page before retrying.

## Productization follow-up

The browser route is mechanical enough to productize as a tracked `bin/fm-*.sh` script that takes a PR and an evidence folder and runs the attach-and-verify loop itself.
Prefer building that script as a follow-up rather than hand-running the loop on every PR; until it exists, this skill is the procedure.
