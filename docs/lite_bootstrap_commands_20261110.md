# Owner-reviewed initialization commands

This change prepares a real operator workflow for the private bootstrap runner.
It does not deploy, enable customer traffic, grant permissions, generate real
keys, or copy fixture state into an installation. Existing data and audit remain
unchanged. The CLI is deliberately absent from the cloud image: the operator
seed stays in the owner's existing encrypted backup.

## Before and after

Previously, the runner supported execution but only tests constructed its signed
requests. Its inspection returned bootstrap progress without the quota pause or
service release state required to recover an uncertain step. An operator would
have had to reproduce signing and recovery logic manually.

The runner now emits `lite-bootstrap-runner-receipt/2`. A read-only inspection
includes its timestamp, quota control and release control. The bootstrap state
is read before and after those reads; a change or an unreadable record stops
inspection. This is not a transactional snapshot of all stores. The executor
still independently checks signatures, expected state, current observations and
CAS conditions when the command runs. Execution receipts have `inspection: null`.

`tools/lite_bootstrap_commands.py` adds two local actions:

1. `prepare`: check separately pinned runner/native configuration and inspection;
   construct the next ordered step or explicitly requested recovery; write a new
   unsigned draft. It makes no cloud calls and creates no observer proof.
2. `sign`: reconstruct that same draft from the pinned inputs, restore an existing
   owner backup using its separate recovery receipt, verify scope and the pinned
   operator public key, and sign a single request. It requires an interactive
   terminal, explicit `SIGN_BOOTSTRAP`, and a hidden passphrase prompt. It does
   not execute the result or create replacement keys.

Public review shows project, namespace, source, image, plan, stage, action and
expiration. Only the operator role is used; it must differ from the observer.
Outputs are create-only files with mode 0600 in an owner-private, nonsymlink
directory. The passphrase and private seeds are not arguments or output. As with
the existing custody implementation, this is not a memory-zeroization guarantee.

The 11/11 [role custody extension](lite_role_custody_20261111.md) also accepts an
operator-only encrypted package with the same manifest and original seed. The
observer package cannot sign operator commands. Combined owner backups remain
compatible; actual two-person custody is still an operational prerequisite.

## Recovery boundaries

- Inspection must be no more than 60 seconds old when preparing **and** signing.
  Reinspect if owner interaction takes longer; an old draft is not silently renewed.
- Signed requests expire within five minutes, the approved provider budget, and
  the original UTC day, whichever ends first. Independent execution observations
  retain their existing 30-second freshness rule. Signing never supplies them.
- Recovery is explicit for the same unfinished stage; eight uncertain attempts
  still require reconciliation. New-stage, wrong-plan and reordered commands stop.
- Subscription recovery uses the existing core's receipt; it does not reactivate
  or regenerate accounts. A paused quota recovery pins the inspected pause hash.
- If a release publication landed but its confirmation was lost, the prepared
  inner request is `service-release-confirm`, not another publication.
- A changed/paused release needs separate review. Old signed requests cannot
  overwrite newer control state. A rejected execute can consume its operational
  budget slice, but cannot debit customer usage or recreate customer records.

## Operator sequence for a future authorized run

This is a preparation procedure, not permission to execute in Google Cloud.

1. Pin the approved runner/native files, source and rebuilt bootstrap image. Use
   the runner's `inspect` operation and retain its complete receipt and SHA-256.
2. Run `prepare --config … --native … --inspection …` with independent hashes,
   source/image, `--stage subscription|quota|release`, and a new output path.
   Add `--recover` only after reviewing an unfinished step.
3. Review the unsigned draft, then `sign` with those same three input paths,
   `--draft`, `--draft-sha256`, existing `--backup`, `--custody-receipt`, explicit
   `--key-id` and a new output path. Confirm locally; never paste a passphrase into
   chat, command arguments or a configuration file.
4. Retain the signed request hash. Separately refresh actual independent observer
   evidence and invoke the private runner within its authorized scope. Preserve
   uncertain outcomes; do not automatically create another request or replay a
   fixture. Reinspect before the next step or recovery.

The provider observer/writer-fence collection, real material custody, approved
resource/IAM plan and real cloud acceptance remain prerequisites. Version-1 runner
receipts are intentionally rejected. A new runner image must be built for this
receipt change; previous `a175a15` image digests are not relabeled.

## Reproducible validation

Use the repository's Python requirements and
`PYTHONPATH=Backend/Flask:tools:engineering/phase2:.`:

```sh
python -m unittest -v test_lite_bootstrap_commands
python tools/lite_bootstrap_commands_probe.py --output /new/path/commands.json
```

The probe uses a synthetic encrypted backup and nine real terminal subprocesses.
Only its temporary test wrapper fixes the fixture clock and rejects socket
connections. The product CLI has no clock override. It checks all three stages,
same-request replay, cancellation, wrong passphrase, no overwrite, hidden private
material, unchanged originals and one synthetic model invocation/one quota debit
through the native service core. This is not Apple Sandbox, production IAM,
segmentation accuracy or real user acceptance.

## 首次啟用的兩份獨立觀察

操作員簽署各步命令時，初始化器另讀兩份由觀察者簽署的事實。一份供訂閱政策確認穩定讀取與遷移工作狀態，一份供初始化器確認客戶入口、舊寫入端及前次初始化工作狀態。此工具位於 tools/lite_bootstrap_observations.py，供受信任的操作程序使用。

以固定的 runner、native 設定及各自的摘要建立 BootstrapObservations。capture 接受獨立採集器與只含 observer 一把金鑰的角色材料，並核對環境和公鑰。採集器須取得真實觀察的起訖時間、涵蓋清冊中的每個寫入端、入口是否封閉、在途工作數量、穩定讀取狀態，以及能回溯原證據的收據摘要。未知值會中止。已觀察到的負面結果會如實簽署。服務 404、空桶和缺少監控資料都無法單獨提供完整證據。

觀察的最長效期為自最早採樣起 30 秒，也受作業預算到期及同一 UTC 日約束。先在核准的稽核位置保存採集收據及 capture 回傳的完整 pair。第三份簽章將原始收據的摘要、整段採樣及兩筆輸出綁在一起。provider 持續阻擋新寫入的條件必須跨越採樣、發布到操作員實際使用的期間。

publish 只透過注入的 store_factory 存取設定指定的兩個觀察位置，各至多一次條件寫入。兩筆寫入相互獨立；若網路中斷，先用 inspect 分別核對原 pair，含已過期的歷史回執。兩筆皆讀回相符才能記錄為 confirmed。若只完成一筆、原觀察仍新鮮且沒有較新或衝突的內容，另一次明確 publish 可補上缺少的一筆。原觀察過期後須重新採樣；較新的內容或同秒衝突不可用舊證據覆寫。confirmed 的語意是兩邊已保存這組觀察，所觀察到的狀態可能禁止啟用，該判定仍由訂閱及初始化執行器各自驗證。

本工具提供簽章、發布與回讀邏輯。真實採集器、僅能寫入兩個觀察物件的服務身分、有效權限及本次切換授權仍由部署環境提供。工具沒有把任意 JSON 簽成現場證據的命令列入口。

首次初始化的每個步驟都要求訂閱與初始化觀察有相同的採樣起點及到期時間；兩份均須滿足各自的封閉與排空條件，且由同一把受信任的觀察者金鑰簽署。新版初始化觀察另簽入訂閱觀察完整封套的 SHA-256，讀取時逐筆核對。先前格式仍依簽署者、時間窗、範圍與排空事實逐一驗證。執行器在讀取訂閱觀察前後比對初始化紀錄的世代與內容，並再次核對期限。這樣即使兩個寫入之間中斷，已有的有效舊紀錄也無法單獨使額度進入啟用狀態。回執列出兩筆的實際世代、觀察到期時間與每項觀察結果，供中斷後對帳。

GCS 回覆限流後，觀察發布器立即停止。操作者可先查回執，再決定是否補上缺少的一筆。若請求已經送達 GCS，回應逾時後仍可能在伺服器完成；執行器在使用前會重驗證據期限。

同秒若出現互相矛盾的已簽署觀察，發布工具保留現有紀錄。操作者須暫停步驟、維持禁止新寫入，並在下一個採樣時間重新取得現場證據。
