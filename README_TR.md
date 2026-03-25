# Multi-Agent Orkestrasyon Sistemi

Tamamen markdown dosyalariyla tanimlanan, kodsuz ve veritabanisiz bir coklu agent sistemi. Agent'lar `.md` dosyalari uzerinden tanimlanir ve Claude Code ile calistirilir. Insan, Orchestrator (`orchestrator/`) uzerinden sisteme yon verir; Orchestrator gorevleri agent'lara yonlendirir. Agent'lar birbirleriyle dogrudan iletisim kurmaz — paylasilan `journal/` uzerinden haberlesirler.

---

## Mimari

```
Insan → Orchestrator → Runner (zamanlama kontrol) → Agent (skill calistirir) → Cikti
                          ↕                              ↕
                    state/ (JSON)                   journal/ (paylasilan hafiza)
                          ↕                              ↑
                    STATUS.md (dashboard)           Tum agent'lar okur
```

| Bilesen | Konum | Rol |
|---------|-------|-----|
| **Orchestrator** | `orchestrator/` | Gorev yonlendirme, pipeline tanimlari, oncelik belirleme |
| **Agent'lar** | `agents/` | Her agent tek bir misyona sahiptir. Zamanlanmis heartbeat dongusunde calisir |
| **Runner** | `RUNNER_SPEC.md` | Otomasyon katmani — zamanlama, calistirma, durum takibi, pipeline isleme. Dil bagimsiz |
| **Bilgi** | `knowledge/` | Statik referans dosyalari. Agent'lar okur ama **yazmaz** |
| **Journal** | `journal/` | Canli paylasilan hafiza. Format: `YYYY-MM-DD_HHMM.md` |
| **Ciktilar** | `outputs/` | Tarihli agent ciktilari. Format: `YYYY-MM-DD_agent-adi_aciklama.md` |
| **State** | `state/` | JSON durum dosyalari (calistirma kayitlari, agent durumlari, pipeline, uyarilar) |
| **STATUS.md** | kok dizin | Otomatik olusturulan dashboard. **Elle duzenlemeyin** |

---

## Klasor Yapisi

```
.
├── orchestrator/           # Orchestrator tanimlari
│   ├── IDENTITY.md         # Orchestrator kimlik ve gorevi
│   ├── PRIORITIES.md       # Oncelik sirasi
│   └── PIPELINES.md        # Pipeline tanimlari
├── agents/                 # Agent tanimlari
│   └── standard-agent/     # Sablon agent (kopyalanarak yeni agent olusturulur)
├── knowledge/              # Statik bilgi dosyalari (marka, strateji, hedef kitle)
├── journal/                # Paylasilan hafiza (agent'lar buraya yazar)
├── outputs/                # Tarihli agent ciktilari
├── templates/              # Yeniden kullanilabilir sablonlar
├── examples/               # Ornek dosyalar
│   ├── podcast-agent/      # Tamamlanmis ornek agent
│   ├── runners/            # Ornek runner uygulamalari (bash, python, node)
│   └── pipelines/          # Ornek pipeline tanimlari
├── state/                  # JSON durum dosyalari (runner tarafindan yonetilir)
│   ├── agents/             # Agent bazinda durum (her agent icin {ad}.json)
│   ├── runs.json           # Tum calistirma kayitlari (append-only)
│   ├── alerts.json         # Aktif ve cozulmus uyarilar
│   └── pipelines.json      # Pipeline durum bilgileri
├── CLAUDE.md               # Claude Code icin proje talimatlari
├── CONVENTIONS.md          # Adlandirma kurallari ve dosya yapisi
├── RUNNER_SPEC.md          # Runner spesifikasyonu
├── STATUS.md               # Otomatik olusturulan sistem dashboard'u
├── AGENT_REGISTRY.md       # Tum agent'larin listesi
├── AGENT_CREATION_CHECKLIST.md  # Agent olusturma kontrol listesi
└── NEW_AGENT_BOOTSTRAP.md  # Adim adim agent olusturma rehberi
```

---

## Orkestrasyon

Orkestrasyon sistemi, agent'larin zamanlanmis sekilde calistirilmasini, durumlarinin takip edilmesini ve otomasyonun saglanmasini yonetir.

### Runner Nedir?

Runner, agent orkestrasyon islemlerini otomatiklestiren bir betik veya programdir. `RUNNER_SPEC.md` dosyasindaki spesifikasyona gore uygulanir ve **dil bagimsizdir** — projenizin kullandigi herhangi bir dilde (Bash, Python, Node.js, Go vb.) yazilabilir.

Runner'in temel gereksinimleri:
1. Diskteki dosyalari (markdown ve JSON) okuyup yazabilmesi
2. Claude Code CLI'i (veya esdeger bir LLM arayuzunu) calistirabilmesi
3. Cron ifadelerini ayristirabilmesi
4. HTTP istekleri yapabilmesi (opsiyonel bildirimler icin — curl, urllib, https)

Runner, Orchestrator'un yerini **almaz**. Orchestrator *neyin* ve *neden* yapilacagini tanimlar; runner ise bunu zamaninda gerceklestiren mekanik katmandir.

### Ornek Runner'lar

`examples/runners/` dizininde uc farkli dilde ornek runner uygulamasi bulunur:

- `runner-bash.sh` — Bash ile yazilmis runner
- `runner-python.py` — Python ile yazilmis runner
- `runner-node.js` — Node.js ile yazilmis runner

Bu orneklerden birini kopyalayip projenize uyarlayabilirsiniz.

### State Sistemi

Durum takibi iki katmanli calisir:

- **JSON (makine icin):** `state/` dizinindeki JSON dosyalari runner tarafindan otomatik olusturulur ve guncellenir. Calistirma kayitlari, agent durumlari, pipeline ilerlemesi ve uyarilar burada tutulur. Bu dosyalar elle duzenlenmemelidir.
- **Markdown (insan icin):** `STATUS.md` dosyasi her runner calistirmasinin ardindan otomatik olarak yeniden olusturulur. Agent durumlari, aktif pipeline'lar, uyarilar ve KPI trendlerini okunabilir bir tablo halinde gosterir.

---

## Calistirma

Runner'i kullanmak icin asagidaki komutlar mevcuttur. Tam sozdizimi kullanilan runner uygulamasina gore degisebilir.

### `runner run`

Zamanlama kontrolu yapar ve suresi gelmis tum agent'lari calistirir. Her calistirmadan sonra durum guncellenir, pipeline'lar islenir, uyarilar degerlendirilir ve `STATUS.md` yeniden olusturulur.

```bash
runner run
```

### `runner run {agent-adi}`

Belirli bir agent'i zamanlama kontrolu yapmadan zorla calistirir (`triggered_by: "manual"`).

```bash
runner run podcast
```

### `runner status`

Guncel `STATUS.md` icerigini ekrana yazdirir. Dosya yoksa once olusturur.

```bash
runner status
```

### `runner pipeline {ad}`

Belirtilen pipeline'i 1. adimdan baslatir. Pipeline tanimi `orchestrator/PIPELINES.md` dosyasindan okunur ve ilk agent hemen calistirilir.

```bash
runner pipeline content-pipeline
```

### `runner alerts`

Tum aktif (cozulmemis) uyarilari listeler.

```bash
runner alerts
```

Bir uyariyi cozumlenmiis olarak isaretlemek icin:

```bash
runner alerts resolve alert_001
```

---

## Pipeline'lar

Pipeline, birden fazla agent'in zincir halinde calismasi icin kullanilan cok adimli is akislaridir. Bir agent'in ciktisi, bir sonraki agent'in tetikleyicisi olur. Pipeline su soruyu yanitlar: "Agent A bittikten sonra ne olmali?"

### Nasil Calisir?

Pipeline sistemi iki katmanlidir:

1. **Agent RULES.md'deki trigger'lar:** Her agent, hangi pipeline'lari tetikleyecegini kendi `RULES.md` dosyasindaki `Triggers` bolumunde bildirir. Runner, bir agent tamamlandiginda bu trigger'lari kontrol eder.
2. **orchestrator/PIPELINES.md'deki merkezi tanimlar:** Pipeline'larin adimlari, kosullari ve hata yonetimi burada tanimlanir. Tum pipeline tanimlari tek bir yerde toplanir.

### Kosul Turleri

Her pipeline adiminin bir sonraki adima gecis kosulu vardir:

| Kosul | Aciklama | Ornek |
|-------|----------|-------|
| `output_exists` | Belirtilen dosyanin var olup olmadigini kontrol eder | `output_exists: outputs/TODAY_research-agent_*.md` |
| `agent_status` | Bir agent'in son calistirma durumunu kontrol eder | `agent_status: review-agent = success` |
| `kpi_above` | Bir agent'in KPI metriginin esik degeri asip asmadigini kontrol eder | `kpi_above: content-writer.articles_published > 3` |
| `manual_approval` | Pipeline'i duraklatir ve insan onayini bekler | `manual_approval: true` |

### Hata Yonetimi

- Herhangi bir adim basarisiz olursa pipeline duraklar ve uyari olusturulur
- Bir adim atlanirsa (`skipped`) neden `state/pipelines.json`'a kaydedilir
- 48 saat icinde tamamlanmayan adimlar `pipeline_stuck` uyarisi tetikler

### Ornek

Tamamlanmis bir pipeline ornegi icin: `examples/pipelines/content-pipeline.md`

Bu ornekte arastirma, icerik olusturma, inceleme ve yayinlama adimlarini iceren uctan uca bir icerik uretim sureci tanimlanmistir.

---

## Izleme ve Uyarilar

Runner, her calistirmadan sonra sistemi otomatik olarak izler ve gerektiginde uyarilar olusturur.

### STATUS.md Dashboard'u

`STATUS.md` dosyasi runner tarafindan her calistirma sonrasinda otomatik olarak yeniden olusturulur. Icerir:

- **Agent Durumu** — Her agent'in son calistirma zamani, durumu, serisi ve bir sonraki zamanlanmis calistirmasi
- **Aktif Pipeline'lar** — Surmekte olan pipeline'larin hangi adimda oldugu
- **Uyarilar** — Cozulmemis aktif uyarilar
- **KPI Trendleri** — Agent bazinda son 4 KPI olcumu

> **Not:** `STATUS.md` elle duzenlenmemelidir — bir sonraki runner calistirmasinda uzerine yazilir.

### Uyari Turleri

| Tur | Kosul | Varsayilan Ciddiyet |
|-----|-------|---------------------|
| `run_failed` | Bir agent'in calistirmasi basarisiz oldu | `warning` |
| `overdue` | Bir agent zamanlanmis 1'den fazla donguyu kacirdi | `warning` |
| `kpi_decline` | Bir agent'in KPI'inda art arda 2+ dusus | `warning` |
| `pipeline_stuck` | Bir pipeline adimi 48 saat icerisinde tamamlanmadi | `critical` |

### Ciddiyet Seviyeleri

| Seviye | Anlami |
|--------|--------|
| `info` | Bilgilendirme amacli, aksiyon gerektirmez |
| `warning` | Dikkat gerektirir, yakin zamanda mudahale edilmeli |
| `critical` | Acil mudahale gerektirir |

### Journal Entegrasyonu

`warning` ve `critical` seviyesindeki uyarilar yalnizca `state/alerts.json`'a yazilmakla kalmaz, ayni zamanda `journal/` dizinine de bir giris olusturulur. Boylece tum agent'lar uyarilardan haberdar olabilir.

### Ciddiyet Yukselme

`overdue` veya `kpi_decline` turundeki bir uyari 7 gun boyunca cozumsuz kalirsa, ciddiyet seviyesi otomatik olarak `warning`'den `critical`'e yukseltilir.

---

## Bildirimler (Opsiyonel)

Sistem, onemli olaylar icin Telegram bildirimleri gonderebilir. `config.json` dosyasinda yapilandirilir:

```json
{
  "notifications": {
    "telegram": {
      "enabled": true,
      "bot_token": "BOT_TOKEN",
      "chat_id": "CHAT_ID",
      "events": ["run_completed", "run_failed", "alert_created", "pipeline_completed"]
    }
  }
}
```

**Kurulum:** [@BotFather](https://t.me/BotFather) uzerinden bir Telegram botu olusturun, chat ID'nizi alin ve `enabled: true` yapin.

**Tamamen opsiyonel** — `config.json` yoksa veya Telegram devre disi ise sistem sessizce calisir. Bildirim hatalari runner'i asla engellemez.

**18 olay** 5 kategoride:

| Kategori | Olaylar |
|----------|---------|
| Agent yasam dongusu | `run_completed`, `run_failed`, `run_skipped`, `agent_first_run`, `agent_overdue`, `agent_streak` |
| Uyarilar | `alert_created`, `alert_escalated`, `alert_resolved` |
| Pipeline'lar | `pipeline_started`, `pipeline_step_completed`, `pipeline_completed`, `pipeline_failed`, `pipeline_stuck` |
| KPI | `kpi_decline`, `kpi_target_hit` |
| Sistem | `weekly_summary`, `system_error` |

**Sessiz saatler** — belirlenen saatlerde kritik olmayan bildirimleri bastirin. Kritik olaylar her zaman gonderilir.

Tam olay katalogu icin `EVENTS.md` dosyasina bakin.

---

## Yeni Agent Olusturma

1. Sablonu kopyalayin: `cp -r agents/standard-agent agents/agent-adiniz`
2. [Dort Temel Ilke](#dort-temel-ilke) dogrultusunda tum dosyalari doldurun
3. Orkestrasyonu yapilandirin: cron zamanlama, trigger'lar, pipeline katilimi
4. `AGENT_REGISTRY.md` dosyasina kaydedin
5. `AGENT_CREATION_CHECKLIST.md` ile dogrulayin

Adim adim rehber icin `NEW_AGENT_BOOTSTRAP.md`, tamamlanmis ornek icin `examples/podcast-agent/` dosyasina bakin.

### Gerekli Agent Dosyalari

| Dosya | Amac |
|-------|------|
| `AGENT.md` | Misyon, KPI'lar, skill listesi, pipeline katilimi, girdi/cikti sozlesmeleri |
| `skills/*.md` | Her skill icin bir dosya, `_SKILL_TEMPLATE.md` formatinda |
| `HEARTBEAT.md` | Cron zamanlama, dongu adimlari, karar agaci, eskalasyon kurallari |
| `MEMORY.md` | Agent-lokal ogrenimler — bos baslar, gercek veriden kazanilir |
| `RULES.md` | YAPABILIR/YAPAMAZ listeleri, devir kurallari, trigger'lar |

---

## Dort Temel Ilke

Her agent dort ilkeyi karsilamalidir:

1. **Olculebilir Hedefler** — `AGENT.md` dosyasinda taban ve hedef degerleriyle tanimlanmis KPI'lar
2. **Odakli Skill'ler** — Her skill bir hedefe bagli olmali; baglilik yoksa silin (`skills/*.md`)
3. **Heartbeat** — Zamanlanmis dongu: oku → degerlendir → calistir → kaydet + cron zamanlama (`HEARTBEAT.md`)
4. **Journal Entegrasyonu** — `journal/` dizininden okur ve yazar

---

## Temel Kurallar

- Agent'lar `knowledge/` ve `journal/` dizinlerinden okur, yalnizca `journal/` dizinine yazar
- Bilgi dosyalari statiktir — agent'lar degisiklik onerir ama dogrudan duzenlemez
- `MEMORY.md` bos baslar; varsayimlarla onceden doldurmak bir anti-pattern'dir
- Her skill bir hedefe hizmet etmeli; her hedefin bir skill'i olmali
- Agent basina en fazla 4 hedef — daha fazlasina ihtiyaciniz varsa iki agent'a bolunn
- Haftalik inceleme zorunludur — inceleme olmadan agent ogrenme
- `STATUS.md` otomatik olusturulur — elle duzenlemeyin
- State JSON dosyalari runner tarafindan yonetilir — elle yapilan degisiklikler takibi bozabilir
- `RULES.md`'deki trigger pipeline adlari `PIPELINES.md`'deki adlarla birebir eslesmeli
- Her yeni ozellik uygun olaylar (event) yayinlamali (`EVENTS.md`'e bakin)
- Herhangi bir sistem dosyasini degistirmeden once `CROSS_REFERENCE.md` dosyasini kontrol edin
- Bildirim hatalari runner'i asla engellememelidir
- `config.json` opsiyoneldir — sistem onsuz da calisir

---

## Referans Dosyalari

| Dosya | Aciklama |
|-------|----------|
| `RUNNER_SPEC.md` | Runner spesifikasyonu — kendi dilinizde ne uygulamaniz gerektigini tanimlar |
| `CONVENTIONS.md` | Adlandirma kurallari, dosya yapisi, state konvansiyonlari |
| `NEW_AGENT_BOOTSTRAP.md` | Adim adim agent olusturma rehberi |
| `AGENT_CREATION_CHECKLIST.md` | Agent olusturma dogrulama kontrol listesi |
| `AGENT_REGISTRY.md` | Tum agent'larin ana listesi |
| `templates/` | Yeniden kullanilabilir cikti formatlari (journal girisi, haftalik inceleme, gorev alimi) |
| `EVENTS.md` | Tam olay katalogu — tetikleyiciler, ciddiyet seviyeleri, mesaj sablonlari |
| `CROSS_REFERENCE.md` | Bir seyi degistirdiginizde neleri guncellemeniz gerektigini gosteren rehber |
| `config.json` | Sistem yapilandirmasi (bildirimler, zaman asimlari, esik degerleri) |
| `examples/` | Tamamlanmis agent (podcast-agent), ornek pipeline, runner uygulamalari |

---

[English README](README.md)
