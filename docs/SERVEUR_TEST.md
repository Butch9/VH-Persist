# Serveur FiveM de test — mise en place

Objectif : un serveur Qbox privé où
- Claude a un accès complet (installation, déploiement de `qbx_persistence`, lecture des logs, corrections) ;
- tes collaborateurs se connectent en jeu pour dérouler `TESTS.md` ;
- rien n'est partagé avec le serveur de production (base, clé, comptes).

## Vue d'ensemble

```
Téléphone (toi) ──► app Claude ──► session Claude ──(Remote Control)──► VPS Linux
                                                                          ├─ claude remote-control (dans tmux)
                                                                          ├─ FXServer + txAdmin (Qbox)
                                                                          └─ MariaDB (base de test)
Collaborateurs ──► FiveM (jeu) ──► VPS:30120      txAdmin (web) ──► VPS:40120
```

Claude accède au serveur par **Remote Control** : Claude Code tourne sur le VPS, connecté à
**ton** compte, et cette conversation (ou une nouvelle) l'utilise. Aucune clé SSH à donner,
aucun port supplémentaire à ouvrir pour Claude.

---

## Étape 1 — Louer un VPS (toi, ~10 min)

| Besoin | Recommandé |
|---|---|
| Système | Ubuntu 24.04 LTS ou Debian 12 (64 bits) |
| Processeur / mémoire | 4 vCPU, 8 Go de RAM (Qbox + quelques joueurs de test) |
| Disque | 80 Go SSD/NVMe |
| Réseau | IPv4 publique, pas de filtrage des ports UDP |
| Région | proche de toi et de tes testeurs (ex. Europe de l'Ouest) |

N'importe quel hébergeur de VPS classique convient (accès **root** obligatoire). Évite les
offres « hébergement FiveM » clé en main : elles ne donnent pas de terminal, donc pas d'accès pour Claude.
Note l'**adresse IP** et le **mot de passe root** reçus.

## Étape 2 — Clé de licence Cfx.re (toi, ~5 min)

Sur portal.cfx.re (connexion avec ton compte Cfx.re), crée une **clé de serveur** pour l'IP du VPS.
Garde-la de côté : elle sera saisie dans txAdmin, jamais dans le dépôt ni dans la conversation.

## Étape 3 — Brancher Claude sur le VPS (toi, ~10 min, depuis le téléphone)

1. Installe une application SSH sur ton téléphone (Termius, JuiceSSH…) et connecte-toi :
   hôte = IP du VPS, utilisateur = `root`, mot de passe reçu.
2. Copie-colle ces commandes une par une :
   ```bash
   apt update && apt -y upgrade && apt -y install curl git tmux
   adduser --disabled-password --gecos "" fivem      # utilisateur dédié (pas root)
   usermod -aG sudo fivem && echo "fivem ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/fivem
   su - fivem
   curl -fsSL https://claude.ai/install.sh | bash   # installe Claude Code
   ```
3. Toujours dans la session `fivem` :
   ```bash
   mkdir -p ~/serveur && cd ~/serveur
   tmux new -s claude          # session qui survit à la déconnexion
   claude                      # se connecter : ouvrir le lien affiché, coller le code
   ```
   Une fois connecté, quitte Claude (`/exit`) puis lance, toujours dans tmux :
   ```bash
   claude remote-control
   ```
   Laisse tourner, puis détache tmux : `Ctrl+b` puis `d`. Tu peux fermer l'application SSH.
4. Reviens ici et dis-moi « le VPS est prêt » : je demande l'accès au dossier `~/serveur`,
   tu valides la demande dans l'app, et je prends la main.

> Ne colle jamais ton mot de passe root ni ta clé Cfx.re dans la conversation.

## Étape 4 — Ce que je fais ensuite (Claude, sur le VPS)

1. **Sécurité de base** : pare-feu (`ufw`) avec seulement SSH (22), FiveM (30120 TCP+UDP) et
   txAdmin (40120 TCP) ; mises à jour automatiques de sécurité ; connexion SSH root par mot de passe
   désactivée une fois que tu as une clé SSH sur ton téléphone (je te guide).
2. **MariaDB** : installation, base `qbx_test` et utilisateur dédié avec mot de passe aléatoire
   (stocké uniquement sur le VPS, dans la config du serveur).
3. **FXServer + txAdmin** : artifact Linux récent (≥ 10731, exigé par qbx_core et `qbx_persistence`),
   lancé dans tmux (ou service systemd), redémarrage automatique.
4. **Qbox** : tu ouvres `http://IP:40120` sur ton téléphone, tu saisis le code PIN que je te donne,
   tu crées ton compte admin txAdmin et tu choisis la recette **Qbox** ; tu colles la clé Cfx.re dans
   txAdmin (pas dans la conversation). Je fournis les identifiants de la base.
5. **qbx_persistence** : clone du dépôt dans `resources/[qbx]/qbx_persistence`, ajout au `server.cfg`
   avec les prérequis du README (`add_ace resource.ox_lib command.add_ace allow`,
   `setr qbx:enableVehiclePersistence false`, `Debug = true` pour les tests), démarrage, vérification
   `GetStatus().ready`, `/pcheck`, logs sans erreur.
6. **Outils de test** : script de mise à jour (`git pull` + `restart qbx_persistence`), rotation des logs,
   sauvegarde quotidienne de la base de test.

## Étape 5 — Accès des collaborateurs

| Besoin | Comment |
|---|---|
| Serveur privé | Liste blanche **txAdmin** (Joueurs → Whitelist) en mode « Approved License » : chaque nouveau joueur est refusé tant qu'un admin ne l'a pas approuvé dans txAdmin. Serveur masqué de la liste publique (réglage fait par Claude, à vérifier en jeu). |
| Se connecter en jeu | Dans FiveM : `F8` puis `connect IP:30120` |
| Droits staff en jeu (`/padmin`, `/pcheck`…) | `add_principal identifier.fivem:<id> group.admin` pour chaque testeur concerné (je les ajoute dans `server.cfg`) |
| Accès au panneau txAdmin | Admin Manager de txAdmin : un compte par collaborateur, avec seulement les permissions utiles (redémarrer, console, liste blanche) |
| Remonter un bug | Copie de la console F8 + `/pprofile` + l'heure ; je lis les logs serveur directement sur le VPS |

Les collaborateurs n'ont **pas** accès au VPS ni à Claude : seulement au jeu et (s'ils en ont besoin)
au panneau txAdmin.

## Étape 6 — Campagne de tests

1. Dérouler `TESTS.md` dans l'ordre (sections numérotées puis A, B, C), à plusieurs pour les tests
   multi-joueurs (anti-doublon, propriétaire réseau, charge).
2. Pour chaque point `À VÉRIFIER` du README : je te dis quoi faire en jeu, je lis le résultat côté
   serveur, je corrige si besoin, je pousse, je redéploie sur le serveur de test.
3. Mesure resmon réelle (TESTS.md C.4) reportée dans `docs/RESMON.md`.

## Coûts et entretien
- VPS : environ 10 à 25 € par mois selon l'hébergeur.
- Clé Cfx.re : gratuite pour un serveur de test.
- Remote Control doit rester lancé (tmux) pour que Claude ait accès. S'il s'arrête (redémarrage du VPS) :
  se reconnecter en SSH, `su - fivem`, `tmux attach -t claude` (ou en recréer un) et relancer
  `claude remote-control`.

## Ce qu'il ne faut pas faire
- Utiliser la base ou la clé du serveur de production.
- Donner l'accès root ou ton compte Claude à un collaborateur.
- Ouvrir le port MariaDB (3306) sur Internet.
