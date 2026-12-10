---
name: task-router
description: "Local, zero-key task complexity and risk classifier. Evaluates user tasks and git changes to assign model tiers (fast, standard, reasoning), risk levels (low, medium, critical), and execution strategies (direct, review, plan_required). Reusable across projects."
---

# Task Router — Локальний класифікатор задач і ризиків

Швидкий (5 мс), детерміністичний інструмент прийняття рішень (System 1) без використання зовнішніх API-ключів чи сторонніх сервісів. Запобігає галюцинаціям, випадковим правкам критичних зон коду та заощаджує токени.

---

## 1. Коли використовувати

- **Перед внесенням змін до коду:** запустити роутер для визначення рівня ризику задачі.
- **Перед делегуванням:** зіставити рівень задачі (`fast`, `standard`, `reasoning`) з матрицею нижче. За замовчуванням пише DeepSeek 1017; важливе рев'ює Sol 6.2 medium.
- **Перед початком рефакторингу чи виправлення багів:** перевірити, чи потрібен повноцінний план реалізації (`plan_required`).

---

## 2. Як запускати

Скрипт знаходиться в папці скіла:

```bash
# 1. Швидка перевірка за промптом і поточним git status (повертає чистий JSON):
python3 .agents/skills/task-router/scripts/route.py "текст задачі або опис змін"

# 2. Перевірка конкретних файлів:
python3 .agents/skills/task-router/scripts/route.py --files "Audio/CoreAudioEngine.swift"

# 3. Перевірка лише за текстом без огляду на git:
python3 .agents/skills/task-router/scripts/route.py "виправити одрук у документації" --no-git

# 4. Читабельний вивід для людини:
python3 .agents/skills/task-router/scripts/route.py "рефакторинг аудіо-буфера" --pretty
```

---

## 3. Матриця рішень та дії агента

| Рівень (`tier`) | Ризик (`risk`) | Стратегія (`strategy`) | Виконавець | Рев'юер |
|---|---|---|---|---|
| **`fast`** | `low` | `direct` | DeepSeek 1017 | тести; окреме рев'ю не обов'язкове |
| **`standard`** | `medium` | `review` | DeepSeek 1017 | свіжий DeepSeek 1017; якщо звук/конфіг/поведінка — Sol 6.2 medium, **лише якщо він не автор**; якщо Sol писав — свіжий DeepSeek 1017 |
| **`reasoning`** | `critical` | `plan_required` | DeepSeek 1017 за планом Sol | Sol 6.2 medium обов'язково, **якщо він не автор**; якщо Sol писав — свіжий DeepSeek 1017 + користувач обов'язково; за можливості — свіжий Sol (не автор); фінальний тест — користувач |
| виняток | `critical`, Sol пише | `plan_required` | Sol 6.2 medium | DeepSeek 1017 (механіка) + користувач обов'язково; критичне — за можливості свіжий Sol (не автор) |

- **Один координатор, один виконавець, один рев'юер** на задачу/прохід.
- Рев'юер не автор, read-only, отримує специфікацію + diff/знімок без пояснень автора.
- **Sol ніколи не рев'ює власну зміну:** якщо Sol автор — рев'ює свіжий DeepSeek 1017; критичне додатково перевіряє користувач обов'язково, а за можливості — свіжий Sol (не автор).
- Лише **DeepSeek 1017** (OpenCode Go) і **Sol 6.2 medium** (Codex). Gemini/Hydrogen, Antigravity, GPT-6 Luna, Claude не використовувати.
- Для `critical` план узгоджується з користувачем; Sol може писати/перевіряти план.
- Після виправлень перевіряти лише змінені області; фінальний тест звуку/UI — за користувачем.

---

## 4. Кастомізація під інші проєкти

Скіл повністю універсальний і переноситься в будь-який інший проєкт простим копіюванням папки `task-router/` у `.agents/skills/`.

За потреби в корені будь-якого проєкту можна створити необов'язковий файл конфігурації `.task-router.json`:

```json
{
  "critical_paths": [
    "Audio/",
    "CoreAudio",
    "Kernel/",
    "Security/",
    "crypto"
  ],
  "low_paths": [
    "\\.md$",
    "\\.json$",
    "Docs/",
    "Assets/"
  ],
  "critical_keywords": [
    "\\barchitecture\\b",
    "\\bhot path\\b",
    "\\bmemory leak\\b"
  ],
  "low_keywords": [
    "\\btypo\\b",
    "\\breadme\\b",
    "\\bпереклад\\b"
  ]
}
```

Якщо конфіг відсутній, роутер використовує вбудовані розумні евристики для виявлення критичних компонентів (CoreAudio, hot-path, багатопоточність, безпека).
