# ⚡ WattMac

**WattMac** est un utilitaire **100 % natif macOS** (barre de menu, Swift 6 / SwiftUI) pour diagnostiquer en temps réel ce qui consomme ta batterie, **nettoyer ou geler** les apps énergivores sans perdre ton travail, et optimiser ton Mac en un clic — **sans `sudo`** et avec une empreinte quasi nulle au repos (~1 Mo de binaire).

---

## Fonctionnalités

- **Diagnostic énergie en temps réel (`IOKit` + `libproc`)**
  - Puissance instantanée en **Watts**, pourcentage batterie, autonomie restante, santé, température et **mini sparkline** temps réel.
  - Répartition visuelle claire : **Apps · Processus de fond · USB-C · Écran/OS**.
  - Regroupement automatique des sous-processus / helpers (Chrome, Electron, WebKit, Docker, Node…) sous leur application parente, avec CPU, RAM, wakeups/s et détection des apps qui empêchent la mise en veille (`🌙`).
- **Clean & ❄️ Geler sans fermer (`SIGSTOP` / `SIGCONT`)**
  - **Nettoyage flexible** : fermer une app (`✕`, ou `⌥ + clic` pour forcer), épingler les apps à **toujours garder** (whitelist persistée), ou nettoyer une sélection avec projection **Watts avant → après** et **gain d’autonomie estimé**.
  - **❄️ Geler une app** : met en pause une app énergivore (`0% CPU`, `0 wakeups/s`) **sans fermer tes fenêtres ni perdre tes onglets**, puis un clic **▶ Reprendre** la réveille instantanément. *(Toutes les apps gelées reprennent automatiquement si tu quittes WattMac.)*
- **3 modes de session en 1 clic**
  - **Autonomie** : baisse l’écran à `45%`, passe en mode sombre, coupe Bluetooth/Wi-Fi uniquement s’ils sont inutilisés, puis propose Mode Éco macOS + Clean.
  - **Confort** : écran `65%`, coupe Bluetooth inutilisé, propose de nettoyer uniquement les processus de fond.
  - **Perf max** : restaure ta luminosité et réactive proprement les radios coupées par WattMac.
- **Conseils contextuels & périphériques USB-C**
  - Inspecte en direct la luminosité écran, le Bluetooth (en évitant de couper tes AirPods/souris connectés), le Wi-Fi déconnecté, le mode Économie d’énergie, le mode Sombre et les **périphériques USB-C branchés** (ex. iPhone en charge, SSD externe, hub).
- **Modèle adaptatif embarqué (100 % local, hors-ligne)**
  - Régression Ridge en ligne (matrice SPD + Cholesky) qui apprend progressivement le profil matériel exact de **ton** Mac (plancher idle, courbe d’écran, W/cœur CPU, périphériques USB-C, et surcoût GPU/caméra par app après tes actions).
- **Automatisation & confort macOS**
  - **Alertes « Vampire »** : notification interactive (*Geler / Fermer / Ignorer*) si un process en arrière-plan vide ta batterie pendant > 3 min.
  - **Auto-Pilot** : bascule automatique en *Autonomie* sous `20%` et retour en *Perf max* au branchement secteur.
  - **Raccourci global `⌥⌘W`**, filtre rapide `⌘F`, **Lancer au démarrage** (`SMAppService`) et retour haptique Trackpad.

---

## Installation rapide (sans Xcode)

> **Prérequis** : macOS 14 (Sonoma) ou plus récent · Apple Silicon (M1/M2/M3/M4) ou Intel (binaire Universal).

1. Télécharge **`WattMac-v1.0.0.zip`** depuis la page [**Releases**](../../releases/latest).
2. Décompresse le zip et glisse **`WattMac.app`** dans `/Applications`.
3. Au **premier lancement** *(l’app est open-source et signée localement sans certificat Apple Developer payant)*, exécute cette commande dans le Terminal pour lever la quarantaine macOS :
   ```bash
   xattr -cr /Applications/WattMac.app
   open /Applications/WattMac.app
   ```
4. Ouvre ensuite WattMac à tout moment depuis la barre de menu ou avec **`⌥⌘W`**.

---

## Compiler depuis les sources

Prérequis : Xcode 16+ / Swift 6 sur macOS 14+.

```bash
git clone https://github.com/Shedzo/wattmac.git
cd wattmac
./scripts/bundle.sh release
open WattMac.app
```

Pour générer un binaire **Universal (Apple Silicon + Intel)** et l’archive `.zip` :

```bash
./scripts/bundle.sh universal
```

Pour exécuter la suite de tests & simulations (16 tests) :

```bash
swift test
```

---

## Confidentialité

WattMac fonctionne **100 % localement** : aucune donnée n’est collectée ni envoyée sur Internet. Les poids du modèle adaptatif sont stockés localement dans `~/Library/Application Support/WattMac/`.

## Licence

Distribué sous licence [MIT](LICENSE).
