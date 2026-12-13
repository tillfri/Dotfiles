# LLM-Wiki (Vorlage)

Langzeitwissen aus den TODO-Ordnern, von einem LLM gepflegt und von mir geprüft.

Das hier ist nur die leere Vorlage. **Wiki-Inhalte gehören nie ins Dotfiles-Repo**,
deshalb kopieren statt verlinken.

## Einrichten

```sh
if [ -e ~/wiki ]; then
  echo "~/wiki existiert schon, nichts kopiert"
else
  cp -r ~/Dotfiles/llm-wiki ~/wiki && git -C ~/wiki init
fi
```

Danach einmal committen, damit die Änderungen des ersten Laufs als Diff sichtbar sind.

## Benutzen

LLM in `~/wiki` starten. Es braucht Lesezugriff auf den TODO-Ordner.

| Ich sage | Es passiert |
|---|---|
| "Lies ANLEITUNG.md und werte aus" | Neues seit dem letzten Stand wandert ins Wiki |
| "Lies ANLEITUNG.md: warum haben wir …?" | Antwort aus dem Wiki, mit Quellen |

Nach dem Auswerten: `git diff` und `git status` prüfen, dann selbst committen.
