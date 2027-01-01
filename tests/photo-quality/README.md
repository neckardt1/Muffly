# Burst evidence trial

**Decision.** Keep the existing preview flow. Prototype agent-requested native crops for close calls. Neither numeric method is safe for choosing or excluding frames. Dot sees the moment and decides which images merit inspection, including soft expressions and deliberate motion. No change to release code, uploads, schema, retention or auto-save.

## Reproduce

Run from the worktree root after lab admission. Use private, fresh output directories under the assigned build directory. The experiment uses only generated pixels and on-device frameworks. No account, camera, image download, hosted job or model service is involved.

```sh
DD=$(tests/lab info | python3 -c 'import sys,json; print(json.load(sys.stdin)["build"])')
tests/photo-quality/run "$DD/first" 15795835952623168955
python3 tests/photo-quality/grade.py "$DD/first" tests/photo-quality/answers.txt
tests/photo-quality/run "$DD/strength" 15795835952623168955 strength
python3 tests/photo-quality/grade.py "$DD/strength"
tests/lab test BurstQualityTests
```

Run only the new suite on the signed spare device under `tests/lab phone` for physical timings. No interactive UI or app account is required. The macOS runner uses Swift 5 mode with optimization. ImageIO and Vision results can vary across OS versions. The checked-in votes describe the first trial only.

For a fresh blind pass omit the seed and keep `key.txt` hidden. For each arm inspect pages 0, 1, 2 from top to bottom, six rows per page. Read the corresponding text file for each row's brief. In the scores and crops arms the three columns show aesthetics, single-face capture quality and subject detail. A dash means unavailable. Only in the crops arm look at the corresponding `native` pages. Choose the clearest requested detail except when the brief asks for a smile or motion trail. Record two different columns in preference order per row, e.g. `31` for right then left, in the format of `answers.txt`. Freeze all three rows of responses before grading. Never use the recorded responses for a different shuffle.

## Findings

One agent reviewed three separately shuffled presentations of the same 18 synthetic triplets. Labels and variant order stayed hidden until all choices were recorded. Each condition has three variations. The agent knew the scene designs, and repeated viewing can help later arms. The 192-pixel overview mimics the large-import sheet size. Every contender in the crops arm got a 192×192 native crop to measure an upper bound on traffic. Points were specified in advance on the same eye or central detail. This measures matched evidence, not the accuracy of automatic subject localization. This is a small diagnostic, with no human preference labels or proof of real-world gain.

| Evidence available | First choice correct | Target in first two | Desirable soft target omitted from first two |
| --- | ---: | ---: | ---: |
| Overview sheet | 17/18 | 18/18 | 0/6 |
| Same views plus scores | 15/18 | 16/18 | 0/6 |
| Same views, scores and native patches | 18/18 | 18/18 | 0/6 |

The thumbnail miss involved low light. With numbers, two low-light targets and one motion target lost first place. All three arms got all three missed-focus eyes, landscape textures, expressive portraits and intentional trails right. Synthetic faces are stylized. On the Mini, Vision returned 54/54 aesthetic scores and only 2/54 single-face scores. Face evidence is sparse and holistic. Never treat a missing score as zero or assume two faces are the same person.

The first estimator compared narrow and wide local steps. Fine repetitive texture sometimes reversed the wide step. Picking the highest focus value alone found only 4/9 fully scored technical targets and would have excluded 3/6 desirable soft images from the first two. The follow-up estimator weights peak transitions by contrast after a local noise check. It found 6/6 fully scored technical targets but abstained on 6/12 technical triplets and would have excluded **5/6** desirable soft images. This second diagnostic reused the fixtures after seeing the key. It has no independent blind rating. It is the Debug inspector's experimental estimator. The runner retains the first estimator for the blind replay.

### Device cost

Physical iPhone 14 Pro Max, iOS 27.3.1, Debug, one serial actor. One run over the same 18 synthetic 1920×1280 JPEGs per mode, warm models. Time includes the app's upright 1024-pixel JPEG preview, optional Vision and requested detail. CPU is process time. RSS is the process high-water mark including XCTest, fixture generation, framework caches and prior modes. These are cumulative peaks. Bytes are preview plus optional JSON and individual JPEG tiles before transport framing. Inventory checksum reads, transfer and development are excluded.

| Mode | Median ms/frame | Total wall s | Total CPU s | Peak MiB | Bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Preview | 17.5 | 0.326 | 0.273 | 308 | 4,471,864 |
| Plus Vision | 31.6 | 0.569 | 0.360 | 334 | 4,472,832 |
| Plus native edge strength | 51.3 | 0.923 | 0.654 | 372 | 4,474,144 |
| Plus all patches | 51.2 | 0.924 | 0.660 | 403 | 4,677,065 |

The Mini replay produced 12,960,476 preview bytes, about 6.9 KB of hints and 610,726 additional crop bytes for 54 frames. At that density 100 requested patches would add about 1.13 MB. The crop expense is primarily native decoding. The test device exposed the 6000×4000 JPEG in a synthetic TIFF/IFD1 file with an ARW suffix and EXIF dimensions. Six repeated checks after preview generation took 100–134 ms and 67–89 ms CPU each. The 15,506-byte patch was delivered only when requested. The test process peaked at 789 MiB including fixture creation, then plateaued. Do not parallelize full-frame decoding or run it across an entire import by default.

ImageIO reported RAW reader errors for the synthetic primary plane. Only the embedded JPEG carried subject detail. A smaller preview or missing source supplied no native score or patch. A camera-made Sony ARW, real compression variant, sensor sharpness, power use and sustained throughput remain unverified. Confirm with controlled, approved synthetic-target camera files before release. The inspector permits native checks only with matching upright pixel dimensions, compatible aspect, a long side of at least 1600 px, a short side of at least 800 px and at most 36 MP. It never requests a RAW development. Full-size JPEG sharpening can still differ from RAW detail.

## Integration proposal

1. Keep the ordinary numbered preview and job paths unchanged. The Debug entry point is `BurstInspector.evidence(in:scope:processor:point:detail:)`. Resolve the owner, batch, parent and zero-based slot in the current [camera inventory](../../apps/ios/CameraPipeline.md). Validate the staged digest. Bind the one-based frame to the active preview catalog on the server using the original part order, preserving cancelled holes. Do not derive it from local array order. Keep the unmodified thumbnail path available on every failure.
2. Default to overview hints. Reuse the existing sanitized preview in production to avoid reopening every original. Allow only an optional versioned, bounded hint per frame on the authenticated private preview channel. Existing clients and catalogs must work without it. No hints in push, analytics, shared URLs or job notifications. Leave paths, identities, hashes, EXIF and GPS off the wire. The local scope check alone cannot authorize a server request. Recheck consent, catalog revision and owner on both sides before exposing any result. Purge evidence with its parent catalog and invalidate on account change.
3. Before selecting, let Dot request specific frame numbers and one normalized top-left point per contender, adjusted for subject motion. Check eyes for expression or focus, or the same salient texture in a landscape. Use `BurstEvidence.comparison` for ordered pages of two to six like-scale images. It rejects duplicate occurrences, mismatched dimensions, stale scope and missing tiles. Never compare independent saliency maxima as a matched pair. For an uncertain subject, weak texture, crop mismatch, unsupported RAW or a compelling soft shot, request the RAW. Scores have no veto. Pause optional native work for pressure, thermal load or cancellation. Keep the hint and crop paths disabled until owner isolation, retries, stale catalog rejection and resource limits pass a private canary.
4. Dot should request several plausible candidates for each distinct moment, including alternates, doubtful focus and different expressions. Use actual remaining bytes, effective rate from successful transfers on this route, owner time preference, available storage and render queue to quote the **whole proposed set**. When the estimate is unknown, show the bytes and uncertainty. Slow transfers can wait or use a narrower set chosen by Dot and the owner. Offer more candidates or defer for a faster route. Never silently truncate, infer speed from Wi-Fi, force a complete upload or promise local processing. The current [curation interface](../../apps/backend/photos/README.md) commits one select list per catalog. Expand before committing it. Post-selection additions require a reviewed protocol change. Use current edits for the final judgment. Keep every original including omissions until an explicit complete owner lock and verified save receipts. This trial performs no discard.
5. Keep the prototype scenario consistent with 12 local originals, ten possible RAW requests, six edits inspected and an owner-chosen keep count. These are example counts, never quotas. In today's worker each selected RAW can trigger a full render. Supporting a cheaper inspection-only RAW stage would need separate work.

### Transfer planning

Illustrative 25 MiB per file. Time is bytes × 8 divided by measured bits per second. These ideal lower bounds exclude retries, multiplexing, queueing, service overhead and downloads. The 1 Gbps scenario assumes a future authorized, tested route. The Mini has no live LAN broker.

| Originals | Temporary input GiB | 20 Mbps | 1 Gbps |
| ---: | ---: | ---: | ---: |
| 10 | 0.24 | 1m 45s | 2.1s |
| 30 | 0.73 | 5m 15s | 6.3s |
| 100 | 2.44 | 17m 29s | 21s |

At 64 MiB each multiply bytes and times by 2.56. The existing object limit is 50 MiB. Larger eligible camera originals use verified 32 MiB parts up to 128 MiB per original. Resume missing parts. A larger unsupported original remains local. Budget for previews, edit outputs, worker reads and temporary storage too. Model rendering separately using measured current HEIC throughput and pending work. The prior JPEG benchmark does not estimate HEIC or hosted capacity. No production jobs, migrations or paid services are part of this test.
