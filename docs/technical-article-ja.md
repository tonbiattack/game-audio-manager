# ゲームごとに音の出力先を切り替える Windows アプリを WPF + .NET 10 で作り直した — 未公開 COM API の ABI を実測で確定させるまで

> この記事は [game-audio-manager](https://github.com/tonbiattack/game-audio-manager) の技術解説です。
> 参照コミット: [`097e8aa`](https://github.com/tonbiattack/game-audio-manager/tree/097e8aa)
> 本文中の `path:行` はすべて上記コミットの実ファイルを指します。

## この記事について

game-audio-manager は、**ゲーム・アプリごとに音声の出力先デバイスを固定し、音量とは独立にミュートできる** Windows 用デスクトップアプリです。もともと PowerShell + WinForms の単一スクリプトとして始まり、現在は C# / .NET 10 / WPF に作り直されています。

この記事は「何ができるか」の紹介ではなく、**なぜその作りになっているのか**の記録です。中心になるのは次の4点です。

1. Windows に公開 API が存在しない「アプリ単位の出力先」を、**COM の vtable を直接叩いて**実現している。しかもそのオフセットは推測ではなく**実測で確定**させた。
2. OS 側の API は「設定を記録する」だけで「いま鳴っている音を動かす」わけではない。この非対称性を、**記録済み / 反映済みを分ける状態機械**として設計に持ち込んだ。
3. COM 相互運用をライブラリに任せず**手書き**している。その理由と、実際に踏んだ罠。
4. ポータブル EXE と MSIX パッケージで**同じコードパスを通す**ためのパッケージ ID 抽象化と、その過程で見つかった「レジストリ書き込みが黙って仮想化される」問題。

事実と推測は明確に分けます。推測には「推測」と明記し、最後に一覧も置きます。

## 何を作ったか（30秒）

- ゲームを起動すると、そのゲームの音だけを指定したスピーカー／ヘッドホンへ自動で切り替える
- ゲームごとに音量とは別の「ミュート」状態を持てる（Discord の通話中にゲームだけ消す、など）
- 常駐してトレイに住み、ウィンドウを閉じても監視は続く
- 配布は自己完結 EXE と MSIX の2形態

アプリの実行下限は `SupportedOSPlatformVersion=10.0.17763.0`（Windows 10 1809）。x64 のみです。音声ポリシー API 自体は Windows 10 1803 以降に存在します（`docs/audio-policy-api.md`）。

## 技術スタックと、その選定理由

| 領域 | 採用 | 実際の指定 | 根拠 |
| --- | --- | --- | --- |
| 言語 / ランタイム | C# / .NET 10 | Core: `net10.0-windows`、App: `net10.0-windows10.0.19041.0` | `src/GameAudioManager.Core/GameAudioManager.Core.csproj`, `src/GameAudioManager.App/GameAudioManager.App.csproj` |
| UI | WPF + [WPF-UI](https://github.com/lepoco/wpfui) 4.3.0 | `UseWPF=true`、`PackageReference WPF-UI 4.3.0` | `src/GameAudioManager.App/GameAudioManager.App.csproj` |
| トレイ常駐 | WinForms `NotifyIcon` | `UseWindowsForms=true` | 同上（コメントに「WinForms はトレイアイコン専用」と明記） |
| 音声 | Core Audio (WASAPI) を直接 P/Invoke / COM | 相互運用は手書き | `src/GameAudioManager.Core/Audio/Interop/AudioInterop.cs` |
| 設定永続化 | JSON + `System.Text.Json` | camelCase、一時ファイル → `File.Move` | `src/GameAudioManager.Core/Configuration/SettingsStore.cs:121-134` |
| テスト | xUnit 2.9.3（+ Pester） | 92 件（C#） | `tests/GameAudioManager.Core.Tests/` |
| 配布 | 自己完結 EXE / MSIX | `scripts/pack-msix.ps1` | `packaging/` |
| CI | GitHub Actions | `.github/workflows/dotnet-tests.yml` | — |
| 旧実装 | PowerShell + WinForms + Pester | — | `game-audio-manager.ps1`, `lib/GameAudio.Gui.ps1` |

### 判断の内訳（事実と推測）

- **事実**: .NET 10 を使っている。`TreatWarningsAsErrors` / `EnableNETAnalyzers` / `AnalysisLevel=latest-recommended` が Core・App 双方で有効。Core は WinRT を一切参照しない（`TargetFramework` に Windows SDK バージョンを付けていない）。
- **事実**: App 側だけ `net10.0-windows10.0.19041.0` にしている。csproj のコメントに理由が書かれています — MSIX の自動起動に `Windows.ApplicationModel.StartupTask` が必要で、その契約が 10.0.19041 を要求するため。実行時の下限は `SupportedOSPlatformVersion=10.0.17763.0` で別に指定し、新しい API は呼び出し側でガードする方針。
- **推測**: WPF を選んだ理由。リポジトリに WinUI 3 / Avalonia との比較記録は**ありません**。旧実装が WinForms だったこと、トレイ常駐と `NotifyIcon` が必須だったこと、単一 EXE で配布したかったことから、WPF + WinForms 併用が最小の移行コストだったのだろう、というのが私の推測です。**設計判断の記録が残っていないのは、このリポジトリの弱点のひとつ**です。

## アーキテクチャ

```
src/
  GameAudioManager.Core/          … UI に依存しない。WinRT も参照しない
    Audio/                        … Core Audio の列挙・セッション・音量・ミュート
      Interop/AudioInterop.cs     … COM インターフェース定義（手書き）
    Routing/                      … 出力先の「記録」（AudioPolicyConfig）
    Watching/                     … 監視ループと、適用判断の純粋関数
    Configuration/                … 設定の読み書き・旧形式の取り込み・移行
    Packaging/AppIdentity.cs      … パッケージ ID の抽象化
    Startup/                      … 自動起動の抽象化（レジストリ実装）
  GameAudioManager.App/           … WPF
    MainViewModel.cs              … 状態の合成点
    DeviceChangeWatcher.cs        … デバイス変更の受信
    Startup/StartupTaskRegistration.cs … 自動起動（MSIX 実装）
```

```mermaid
flowchart LR
  subgraph App["GameAudioManager.App (WPF)"]
    VM[MainViewModel]
    DCW[DeviceChangeWatcher<br/>message-only window]
    TRAY[NotifyIcon]
  end
  subgraph Core["GameAudioManager.Core"]
    W[WatcherService<br/>polling timer]
    RE[RoutingEngine<br/>pure decision]
    DEV[CoreAudioDeviceService]
    SES[CoreAudioSessionService]
    ROUT[AudioPolicyConfigRoutingService<br/>vtable call]
  end
  OS[("Windows<br/>Core Audio / MMDevice")]
  REG[("HKCU<br/>DefaultEndpoint")]

  TRAY --> VM
  DCW -- WM_DEVICECHANGE --> VM
  VM -- 変更通知 --> W
  W -- Decide() --> RE
  W --> SES
  VM --> DEV
  SES --> OS
  DEV --> OS
  W --> ROUT
  ROUT -- RoGetActivationFactory --> OS
  ROUT -- 記録 --> REG
```

責務の切り方は「**UI を消しても動く部分を Core に置く**」です。Core には `System.Windows` も WinRT も出てきません。その代わり、WPF 依存のもの（`NativeWindow` によるメッセージ受信、`Dispatcher` へのマーシャリング、トレイアイコン）は全部 App 側に寄せてあります。

### データの流れ（1 監視サイクル）

1. `WatcherService` のタイマーが `WatchIntervalSeconds`（1〜3600 秒にクランプ、`src/GameAudioManager.Core/Watching/WatcherService.cs:163`）で発火
2. ルール対象プロセスの一覧を取り、各プロセスの識別子を `"{pid}:{StartTime.ToUniversalTime().Ticks}"` で作る（同 `:271`）
3. デバイス一覧を取得し、`RoutingEngine.Decide(...)` に丸ごと渡す
4. `Decide` は「今回は何もしない / 記録する / 再適用する」を返すだけの**純粋関数**
5. 適用が必要なら `AudioPolicyConfigRoutingService` が OS に記録
6. 結果を `MainViewModel` に返し、UI スレッドへマーシャリングして表示

`Decide` が純粋関数なので、**OS もデバイスもプロセスも無しでテストできます**。これがテスト戦略の土台です。

## 実装のこだわり

### 1. 公開 API が無いなら vtable を叩く — ただしオフセットは実測で確定させる

Windows には「このアプリの音はこのデバイスへ」を設定する**公開 API がありません**。現実的な唯一の経路が、非公開の `Windows.Media.Internal.AudioPolicyConfig` です。EarTrumpet と SoundVolumeView も同じ経路を使っている、と `docs/audio-policy-api.md` に記録しています。

このアプリは `Windows.Media.Internal.AudioPolicyConfig` のアクティベーションファクトリを取得し、**vtable を直接インデックスして**メソッドを呼んでいます。

```csharp
// src/GameAudioManager.Core/Routing/AudioPolicyConfigRoutingService.cs:47-49
private const int FirstMethodSlot = 6;      // IInspectable header
private const int SetMethodIndex = 19;      // members declared before SetPersisted…
private const int GetMethodIndex = 20;
```

```csharp
// 同 :369-375
var vtable = Marshal.ReadIntPtr(instance);
...
return Marshal.ReadIntPtr(vtable, (FirstMethodSlot + methodIndex) * IntPtr.Size);
```

スロット 0〜5 は `IInspectable`（`QueryInterface` / `AddRef` / `Release` / `GetIids` / `GetRuntimeClassName` / `GetTrustLevel`）なので、`6 + 19 = 25` が `SetPersistedDefaultAudioEndpoint` になります。これは `docs/audio-policy-api.md:25-36` にスロット表として残しています。

#### なぜ WinRT として呼ばないのか

`[ComImport]` + `InterfaceIsIInspectable` で素直に宣言すると、.NET は実行時にこう言います。

```
PlatformNotSupportedException: Marshalling as IInspectable is not supported in the .NET runtime
```

つまり **.NET からは WinRT インターフェースを普通の COM として扱えない**。だからファクトリのポインタだけ受け取り、あとは自分で vtable を読む、という手段になります。

#### このオフセットが正しいと、どうやって確かめたか

ここが一番大事なところです。**間違ったオフセットでも `S_OK` が返ってくる**からです。

実測結果（`docs/audio-policy-api.md:40-43`）:

| オフセット | Set の HRESULT | レジストリへの書き込み |
| --- | --- | --- |
| `6 + 19` | `0` | あり（3 ロール分） |
| `3 + 19` | `0` | **なし** |

`3 + 19` は「`IInspectable` ヘッダを数え忘れた」場合のオフセットです。**HRESULT は成功を返すのに、何も起きていない。** もし戻り値だけを見て「動いた」と判断していたら、このアプリは静かに壊れていました。

だから検証は「戻り値」ではなく「**副作用**」で行いました。

- レジストリ `HKCU\Software\Microsoft\Multimedia\Audio\DefaultEndpoint` に 3 ロール分（`000_000` / `001_000` / `002_000`）書かれたか
- UI から実行して、実際に対象アプリのセッションが移動したか
- リセットで既定に戻るか

この「戻り値ではなく副作用で確かめる」という原則は、`SetPersistedDefaultAudioEndpoint` が **`Console` / `Multimedia` / `Communications` の 3 ロール全部に書く**必要があることにも現れています。1 つでも失敗したら全体を失敗として扱います。

```csharp
// 同 :319 付近
foreach (var role in new[] { ERole.Console, ERole.Multimedia, ERole.Communications })
{
    roleHr = call(factory, processId, (int)EDataFlow.Render, (int)role, hstring);
    ...
}
```

#### その他の実測で分かったこと

- **デバイス ID は完全な形式でなければならない**。短い ID を渡すと `E_INVALIDARG (0x80070057)`。必要なのは `\\?\SWD#MMDEVAPI#<id>#{e6327cad-dcec-4949-ae8a-991e976a79d2}` の形（`同 :277` の `BuildEndpointPath`）。
- **OS ごとに IID が違う**。Windows 11 21H2 以降は `ab3d4648-e242-459f-b02f-541c70306324`、それ以前は `2a59116d-6c4f-45e0-a74f-707e3fef9258`。前者で失敗したら後者へフォールバックします（`同 :390`）。
- **取得系は使えない**。`GetPersistedDefaultAudioEndpoint` は書き込み成功後でも**空の HSTRING** を返します。つまり「いま何が設定されているか」を OS に聞く手段が無い。だからこのアプリは、**自分が保存した設定を正とする**設計にしています。取得できなかったことを「設定されていない」と解釈して上書きすると、ユーザーの設定を壊すので、`null` を返して判断を放棄します。

この「読めない API は読まない」という割り切りが、後述の状態機械の必要性にも繋がっています。

### 2. 「記録された」と「反映された」を分ける

`SetPersistedDefaultAudioEndpoint` は**ポリシーを記録するだけ**です。いま鳴っているセッションを即座に動かすわけではありません。実際に効くのは、そのアプリの音声セッションが**作り直されたとき**です。

この非対称性を無視すると、「設定したのに音が出てるスピーカーが変わらない」というバグになります。そこで結果の型に、この区別をそのまま持たせました。

```csharp
// src/GameAudioManager.Core/Audio/AudioModels.cs:85
public sealed record RoutingResult(bool Recorded, bool AppliedToLiveSession, string Message)
```

「記録はできたが、いまのセッションには反映されていない」を**正常な状態として表現できる**のがポイントです。UI もそれに応じたメッセージを出し分けます。

そして監視ループ側は、「記録した」を「反映された」と勘違いしないように、適用状態を明示的に持ちます。

```csharp
// src/GameAudioManager.Core/Watching/RoutingEngine.cs:47
public static WatchDecision Decide(
    AppRule? rule,
    bool isRunning,
    string? processIdentity,
    IReadOnlyList<AudioDevice> devices,
    AppWatchState state)
```

`AppWatchState` は「どのプロセス実体に」「どのデバイスへ」「いつ適用したか」を覚えていて、次のいずれかが変わったら `Applied` を落とします（`同 :89`）。

```csharp
if (state.ProcessIdentity != processIdentity
    || !deviceAvailable
    || !state.DeviceAvailable
    || !string.Equals(state.DestinationDeviceId, destination, StringComparison.OrdinalIgnoreCase))
{
    state.Applied = false;
}
```

`Applied` が立っていれば何もしない（`同 :101`）。立っていなければ再適用する。これで次の性質が自然に得られます。

| 状況 | 挙動 |
| --- | --- |
| ゲームを再起動した | プロセス識別子が変わる → 再適用 |
| 設定したデバイスを抜いた | `DeviceAvailable` が false → `Applied` を落とす |
| デバイスを挿し直した | 再び利用可能になる → 再適用 |
| 適用に失敗した | `MarkFailed` で `Applied` は立たない → 次の周期で再試行 |
| プロセスもデバイスも変化なし | 何もしない（毎周期 COM を叩かない） |

プロセス識別子に**起動時刻の Ticks** を混ぜているのは、PID の再利用対策です。PID だけだと、別のプロセスが同じ PID を引いたときに「同じプロセスだ」と誤認します。

```csharp
// src/GameAudioManager.Core/Watching/WatcherService.cs:271
$"{process.Id}:{process.StartTime.ToUniversalTime().Ticks}"
```

**この設計の効能**: `Decide` が純粋関数なので、上表の全行がユニットテストで固定できます。実際 `RoutingEngineTests.cs` に 12 件のテストがあり、OS もデバイスも不要です。

### 3. COM 相互運用を手書きする

`AudioInterop.cs` は約 220 行の手書き COM 定義です。ライブラリ（NAudio など）を使わなかった理由は、**このアプリが必要とする範囲が狭く、かつ失敗の扱いを自分で握りたかった**からです。実際に踏んだ罠を4つ挙げます。

**(a) すべてのメソッドに `[PreserveSig]` を付ける**

```csharp
// src/GameAudioManager.Core/Audio/Interop/AudioInterop.cs:72-75
[PreserveSig] int EnumAudioEndpoints(EDataFlow dataFlow, DeviceStateMask stateMask, out IMMDeviceCollection devices);
[PreserveSig] int GetDefaultAudioEndpoint(EDataFlow dataFlow, ERole role, out IMMDevice device);
```

既定の挙動では HRESULT が例外に変換されます。それだと「失敗した理由」を細かく扱いにくく、`E_NOTFOUND`（デバイスが無い）と本当のエラーを同じ扱いにしてしまいがちです。HRESULT を値として受け取り、呼び出し側で判断します。

**(b) 派生インターフェースは基底のメンバーを先に全部並べる**

`IAudioSessionControl2` は `IAudioSessionControl` を継承しています。C# のインターフェース定義では継承を書けますが、COM の vtable は**基底のメンバーが先頭に並んだ1本の配列**です。宣言順を間違えるとスロットがずれ、**PID として無関係な値を読む**などの壊れ方をします。コンパイルは通るので、これは実行時の挙動でしか気づけません。定義側にコメントで理由を残しています。

**(c) `PropVariant` は必ず `PropVariantClear` する**

`IPropertyStore.GetValue` が返す `PROPVARIANT` は、文字列などのリソースを所有しています。`PropVariantClear` を呼ばないとリークします。デバイス名の取得は、`PKEY_Device_FriendlyName`（`a45c254e-df1c-4efd-8020-67d146a850e0`, pid 14）を第一候補にし、空なら `PKEY_Device_DeviceDesc`（pid 2）へフォールバックします。デバイスによっては FriendlyName が空だからです。

**(d) デバイス変更の通知は `SystemEvents` を使わない**

このリポジトリの記録では、`Microsoft.Win32.SystemEvents.DeviceChange` は .NET Framework には存在するが .NET には引き継がれなかった、と説明しています（`src/GameAudioManager.App/DeviceChangeWatcher.cs:9-12`）。そこで **メッセージ専用ウィンドウ**を作り、`WM_DEVICECHANGE` を直接受けます。

```csharp
// src/GameAudioManager.App/DeviceChangeWatcher.cs:14,27
internal sealed class DeviceChangeWatcher : NativeWindow, IDisposable
...
Parent = new IntPtr(-3), // HWND_MESSAGE: receive broadcasts, never shown
```

`HWND_MESSAGE` のウィンドウは画面に出ず、ブロードキャストだけ受け取れます。これで「デバイスが抜き差しされたら即座に状態を作り直す」を、ポーリング周期を待たずに実現しています。

### 4. ポータブル版と MSIX 版で同じコードを通す

配布形態が2つあると、たいてい「設定ファイルの場所」「二重起動の防止」「自動起動の方法」が分岐して、片方だけ壊れます。そこで**パッケージ ID を1つの値に畳んで**、上位は分岐を意識しない形にしました。

```csharp
// src/GameAudioManager.Core/Packaging/AppIdentity.cs:21,30,40-41,68-69
public sealed record AppIdentity(string? PackageFamilyName, string LocalApplicationData)
{
    public bool IsPackaged => !string.IsNullOrWhiteSpace(PackageFamilyName);

    public string SettingsDirectory => IsPackaged
        ? Path.Combine(LocalApplicationData, "Packages", PackageFamilyName!, "LocalState", SettingsFolderName)
        ...

    public string SingleInstanceName => IsPackaged
        ? SingleInstanceBaseName + "." + PackageFamilyName
```

判定は `GetCurrentPackageFamilyName` の戻り値（`APPMODEL_ERROR_NO_PACKAGE = 15700` なら非パッケージ）で行います（`同 :79-91`）。マニフェストを読むのではなく OS に聞くので、loose registration（開発時の登録）でも正しく判定できます。

#### 見つかった問題: レジストリ書き込みが黙って仮想化される

当初は自動起動を `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` で実装していました。ポータブル版では問題なく動きます。MSIX 版で **`IsEnabled()` は `true` を返すのに、パッケージの外から見ると値が存在しない**、という状態になりました。MSIX はレジストリ書き込みを仮想化するので、書き込んだ本人には見えるが他者には見えない、という古典的な落とし穴です。ユーザーから見ると「自動起動をオンにしたのに起動しない」。

そこで MSIX 版だけ `Windows.ApplicationModel.StartupTask` に切り替えました。

```csharp
// src/GameAudioManager.App/App.xaml.cs:150-154
private static IStartupRegistration CreateStartupRegistration(AppIdentity identity)
    => identity.IsPackaged
        ? new StartupTaskRegistration()
        : new RunKeyStartupRegistration();
```

`StartupTask` は OS が状態を所有するので、ユーザーが「設定 → アプリ → スタートアップ」で無効化すると `DisabledByUser` を返します。`RequestEnableAsync` を呼んでも**有効化を拒否されることがある**ので、結果を確認して UI に反映します（トグルを勝手に ON にしない）。

ここでもう1つ罠がありました。`startupTask` 拡張は**マニフェストの `<Application>` の中**に置かなければならず、パッケージ直下の `<Extensions>` に置くと `makeappx` が `C00CE014` で落ちます。XML の見た目は自然なのに失敗するので、CI にマニフェスト検証（`tests/msix-manifest.tests.ps1`）を入れて固定しました。

#### 設定の移行

ポータブル版から MSIX 版へ移ると、`%LOCALAPPDATA%\GameAudioManager\settings.json` は `LocalState` に移ります。初回起動時に**既存設定が無い場合だけ**取り込みます（`SettingsMigration.ImportIfMissing`）。上書きも削除もしません。

なお、MSIX のファイル仮想化は「既に存在するフォルダは実パスへ、新規フォルダは `LocalCache` へ」という挙動をします。つまり**アップグレードと新規インストールで保存先が変わり得る**。これを避けるため、あえて `LocalState` を明示的に選んでいます。この挙動は `docs/msix-verification.md` に実測として残しています。

## スレッドと UI

WPF の UI スレッドを止めないこと、COM を正しいスレッドで扱うこと、そして「同じ操作を二重に走らせない」ことの3点に気を使っています。

**COM 呼び出しは背景スレッドへ**。デバイス列挙は UI スレッドでやると引っかかりを感じる程度に時間がかかることがあるため、`Task.Run` に逃がします。

```csharp
// src/GameAudioManager.App/MainViewModel.cs:281
var devices = await Task.Run(() => _devices.GetRenderDevices()).ConfigureAwait(true);
```

`ConfigureAwait(true)` で UI スレッドに戻してからコレクションを差し替えます。

**監視スレッドから UI へは `Dispatcher.BeginInvoke`**。タイマーコールバックはスレッドプール上で走るので、`ObservableCollection` を直接触ると例外になります。

```csharp
// 同 :549,554
_dispatcher.BeginInvoke(() => ApplyStatuses(statuses));
_dispatcher.BeginInvoke(() => StatusMessage = Localization.Instance.Format("StatusWatchCycleFailed", message));
```

**単一実行ガード**。`IsBusy` で「適用中に別の操作が来たら捨てる」ようにしています（`同 :729-747`）。非同期の適用処理が重なると、同じアプリに対して記録が二重に走ったり、状態機械の前提が崩れたりするためです。

```csharp
// 同 :731-736
if (IsBusy) { return; }
IsBusy = true;
try { ... } finally { IsBusy = false; }
```

**監視を別プロセスにしない**。旧 PowerShell 版は「GUI プロセス + 監視プロセス」の2本立てでしたが、C# 版は**同一プロセス内のタイマー**にしました。プロセス間の状態同期も、監視プロセスの死活管理も要らなくなります。トレイ常駐する以上、プロセスは元々生き続けるので、分ける理由が無くなりました。

## テスト戦略

**92 件のユニットテストが、音声デバイスの無い CI ランナーで通ります。** これが設計の良し悪しを一番よく表しています。

| ファイル | 件数 | 何を固定しているか |
| --- | --- | --- |
| `DevicePriorityTests.cs` | 18 | 出力先デバイスの優先順位決定 |
| `RoutingEngineTests.cs` | 12 | 「何もしない / 記録 / 再適用」の判断 |
| `AudioPolicyConfigRoutingServiceTests.cs` | 10 | 記録処理の分岐（成功・部分失敗・未対応） |
| `StartupSupportTests.cs` | 9 | 自動起動の登録・解除 |
| `AudioPolicyConfigFailureTests.cs` | 8 | 未対応 OS・不正デバイス・部分失敗 |
| `LegacyImporterTests.cs` | 8 | 旧 PowerShell 設定の取り込み |
| `AppIdentityTests.cs` | 6 | パッケージ判定とパス導出 |
| `SettingsStoreTests.cs` | 6 | 読み書き・破損時の扱い |
| `SettingsMigrationTests.cs` | 5 | 移行の冪等性 |
| `StartupRegistrationTests.cs` | 5 | レジストリ実装 |
| `WatcherServiceTests.cs` | 5 | 監視サイクル |

工夫した点を3つ。

**(1) 失敗経路をテストするためにファクトリを注入できる**

`AudioPolicyConfigRoutingService` は、内部コンストラクタで「ファクトリ取得関数」を受け取れるようにしています（`InternalsVisibleTo` でテストから触れる）。これにより「21H2 IID が無い OS」「デバイス ID が不正」「3 ロールのうち1つだけ失敗」といった経路を、実機なしで再現できます。**失敗経路を明示的にテストしている**のは意図的です。成功するのは当たり前で、壊れるのはいつも失敗経路だからです。

**(2) 機能の有無を「能力」として問い合わせる**

未対応 OS では「設定できない」ではなく「この機能は使えません」と UI に出します。`IRoutingCapability` で能力を返し、UI はそれを見て表示を変える。例外を投げて握りつぶすより、状態として表現するほうが UI が素直になります。

**(3) 副作用の検証は PowerShell テストへ**

「レジストリに書かれたか」「設定ファイルが実際にできたか」といった副作用は、C# のユニットテストではなく `tests/` 配下の Pester テストで確認しています。`tests/repo-layout.tests.ps1` のような「リポジトリの規約を守っているか」を見るテストもあります。地味ですが、人間がレビューで見落とす類の崩れを機械的に止められます。

## 性能の実測

`docs/performance.md` に記録した実測値です。条件: Windows 11 build 26300 / .NET 10 / WPF-UI 4.3.0 / 監視 5 秒間隔 / ルール1件（Chrome）/ アイドル状態。

| 状態 | CPU | ワーキングセット |
| --- | --- | --- |
| ウィンドウ表示・60 秒 | 2.1 % | 276 → 271 MB |
| トレイに格納・60 秒 | 2.03 % | 273 → 269 MB |
| 最適化後（非起動アプリのセッション列挙を省略） | 1.88 % | 261 → 266 MB |

常駐アプリとしては CPU 2 % 前後は**軽いとは言えません**。監視間隔 5 秒で毎回プロセス一覧を走査しているためです。最適化で 2.1 % → 1.88 % まで下がりましたが、根本的には「短い間隔で全プロセスを見る」構造のコストです。

**測っていないこと**（記事として正直に書いておきます）:

- 監視間隔を変えたときの比較（1 秒 / 5 秒 / 30 秒）
- ルール 10 件での挙動
- ゲーム起動時のスパイク
- 長時間（数日）稼働でのメモリリーク

どれも「たぶん大丈夫」ですが、**測っていないので断定しません**。

## 制約と既知の問題

**OS バージョン**。実測できたのは Windows 11 build 26300 のみ。Windows 11 21H2 以降 / それ以前 / Windows 10 は「IID が存在するはず」という想定で、フォールバックを実装してあるが未検証。音声ポリシー API の IID は Windows 10 1803 以降に存在するという記録で、それより前は非対応です（アプリの実行下限は 1809 なので、1803〜1808 は実質対象外）。

**取得系 API が使えない**。前述のとおり `GetPersistedDefaultAudioEndpoint` は空を返すため、「OS に聞いて同期する」ことができません。アプリの設定ファイルが唯一の真実です。設定ファイルを消すと、OS 側には前のポリシーが残ったままになります。

**MSIX の WACK**。Windows App Certification Kit は総合 PASS（24 テスト）ですが、任意テストの「ブロック済みの実行可能ファイル」だけ FAIL します。自己完結 .NET バンドルが `CreateProcessW` / `ShellExecuteW` の参照文字列 `bash` / `Reg` などを含むための**誤検知**で、アプリはこれらを起動しません。ただし Store 審査で説明を求められる可能性はあります。

**Store ポリシーのリスク**。Microsoft Store ポリシー 10.2.8 は「文書化されていない、またはサポートされていない方法での API 使用」を禁じています。このアプリは明示的にその領域を使っています。同じ API を使うアプリ（EarTrumpet など）は Store で配布されていますが、**審査結果は未確定**です。配布戦略としては、自己完結 EXE を主、MSIX を従に置いています。

**同時実行**。ポータブル版と MSIX 版は別プロセスとして同時に起動できてしまいます（ミューテックス名が違うため）。同じチャネルの二重起動は1プロセスに抑えていますが、異なるチャネル間は止めていません。

## 代替案とトレードオフ

| 選択肢 | 採らなかった理由 |
| --- | --- |
| `IPolicyConfig` を使う | こちらも非公開で、OS バージョンによって IID と vtable が動く（推測を含む）。`AudioPolicyConfig` のほうが対象範囲が狭く、必要な2メソッドだけ叩ける |
| 公開 API だけで実現 | 存在しない。既定デバイスの変更はできるが、アプリ単位はできない |
| NAudio などのライブラリ | 列挙・音量・ミュートは賄えるが、出力先の記録は結局自前。失敗の扱いを握るため、必要な範囲だけ手書きした |
| `IMMNotificationClient` でイベント駆動 | デバイス変更は拾えるが、**ゲームの起動とセッション生成は確実に通知されない**。結局ポーリングが必要になる。ポーリング1本に絞ったほうが状態の見通しが良い |
| 監視を別プロセスに分離 | プロセス間同期と死活管理のコストが増える。トレイ常駐でプロセスは元々生き続けるので、分ける利点が無い |
| WinUI 3 | トレイ常駐の仕組みが標準で無く、`NotifyIcon` 相当を自前で作る必要がある（推測を含む） |
| Avalonia | クロスプラットフォーム化の利点が無い。このアプリは Windows の COM に全面的に依存している（推測を含む） |

**正直に言うと**、WPF / WinUI 3 / Avalonia の比較はリポジトリに記録がありません。上の2行は「そう考えたのだろう」という推測です。

## 事実と推測の一覧

記事の信頼性のために、明示しておきます。

**実測・実コードで確認した事実**

- `6 + 19` のオフセットで書き込みが起こり、`3 + 19` では起こらないこと
- 短いデバイス ID が `E_INVALIDARG` になること
- `GetPersistedDefaultAudioEndpoint` が空を返すこと
- .NET が `InterfaceIsIInspectable` をマーシャリングできないこと
- MSIX 内でレジストリ `HKCU\Run` が仮想化され、外部から見えないこと
- `startupTask` 拡張が `<Application>` 内でなければ `makeappx` が `C00CE014` で失敗すること
- 92 件のテストがデバイス無しで通ること
- 上記の性能値
- WACK の総合 PASS と、任意テスト1件の FAIL（誤検知）

**未検証**

- Windows 11 21H2 以外のビルド、Windows 10 での動作
- 監視間隔を変えたときの性能
- ルール多数時の挙動、長時間稼働でのリーク
- Microsoft Store の審査結果

**推測**

- WPF を選んだ理由（比較記録が無い）
- WinUI 3 / Avalonia を見送った理由
- 性能値がゲームプレイに与える影響

## おわりに

このアプリで面白かったのは、**OS が「記録」と「反映」を分けている**という事実が、そのまま設計の中心になったことです。「設定した」と「効いた」は違う。それを型と状態機械で表現すると、テストも UI も自然に素直になりました。

もう1つは、**未公開 API を触るときは戻り値ではなく副作用で確かめる**という原則です。`S_OK` を返しながら何もしていない呼び出しは、いちばん危険な失敗です。

同じ領域を触る人の役に立てば、`docs/audio-policy-api.md` の実測表が誰かの1日を節約するはずです。

## 参考

- リポジトリ: [tonbiattack/game-audio-manager](https://github.com/tonbiattack/game-audio-manager)
- [`docs/audio-policy-api.md`](https://github.com/tonbiattack/game-audio-manager/blob/097e8aa/docs/audio-policy-api.md) — 非公開 API の実測記録（スロット表・IID・検証マトリクス）
- [`docs/msix-verification.md`](https://github.com/tonbiattack/game-audio-manager/blob/097e8aa/docs/msix-verification.md) — MSIX 化の検証記録
- [`docs/performance.md`](https://github.com/tonbiattack/game-audio-manager/blob/097e8aa/docs/performance.md) — 性能実測
- [`docs/dotnet-migration.md`](https://github.com/tonbiattack/game-audio-manager/blob/097e8aa/docs/dotnet-migration.md) — PowerShell からの移行記録
