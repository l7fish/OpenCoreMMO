# Fantasy World OCM 測試資料庫初始化

這個工具用來修復「OCM 基礎資料庫 Schema 與 worlds.id=1 缺少」的測試環境問題。

## 使用前提

- 只使用資料庫名稱含 `test` 或 `dev` 的隔離測試資料庫。
- Fantasy World 根目錄的 `.env` 已有 `OCM_POSTGRESQL_CONNECTION_STRING`。
- .NET 10 SDK、PostgreSQL Command Line Tools 已安裝。
- OCM repository 已切換到此修復分支（由最新 `develop` 建立）。

## 執行

在 PowerShell：

```powershell
.\scripts\initialize-fantasy-world-test-db.ps1
```

預設會讀取同層 `C:\GameServer\Fantasy-World\.env`。如路徑不同：

```powershell
.\scripts\initialize-fantasy-world-test-db.ps1 -EnvFile "C:\GameServer\Fantasy-World\.env"
```

## 安全行為

- 若 public schema 完全沒有資料表，使用 OpenCoreMMO 原生 `NeoContext` EF model 執行 `EnsureCreated`，建立原生資料表與 model seed（包含 world id 1）。
- 若資料庫已有資料表，只有在 `accounts`、`player`、`worlds` 三個核心表都存在且 `worlds.id=1` 存在時才繼續。
- 若偵測到部分 schema 或缺少 world seed，立即停止，不會 drop、truncate、清空或猜測補表。
- 僅對 test/dev DB 套用 integration migrations 001/002。
- 最後執行既有 provisioning smoke test；測試只會建立並清理自己產生的測試 UID 對應 account/player，不會刪除其他玩家資料。
- 不會讀取、輸出或修改 Firebase 玩家資料。
