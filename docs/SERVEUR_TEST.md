# Serveur FiveM de test — mise en place

Objectif : un serveur Qbox privé, **polyvalent**, pour tester n'importe quel script avant la production :
- Claude a un accès complet (installation, déploiement des scripts, lecture des logs, corrections) ;
- tes collaborateurs se connectent en jeu pour tester ;
- on peut repartir d'un état propre à tout moment (base de référence restaurable) ;
- rien n'est partagé avec le serveur de production (base, clé, comptes).

`qbx_persistence` n'est qu'un des scripts qui y seront testés.

## Vue d'ensemble

```
Téléphone (toi) ──► app Claude ──► session Claude ──(Remote Control)──► VPS Linux
                                                                          ├─ claude remote-control (dans tmux)
                                                                          ├─ FXServer + txAdmin (Qbox de base)
                                                                          ├─ resources/[test]/<script> (un dossier par script testé)
                                                                          └─ MariaDB (base de test + sauvegarde de référence)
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
| Processeur / mémoire | 4 vCPU, 8 Go de RAM (Qbox + plusieurs scripts + une dizaine de testeurs) ; 6–8 vCPU / 16 Go pour des tests de charge |
| Disque | 80 Go SSD/NVMe minimum (scripts, cartes/MLO, sauvegardes) |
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
5. **Base de référence** : une fois Qbox installé et fonctionnel, sauvegarde complète de la base
   (`reference.sql`) : on la restaure pour repartir d'un état propre entre deux campagnes de tests.
6. **Outils du serveur** (dans `~/serveur/outils/`, utilisables par moi et par toi en SSH) :
   | Commande | Effet |
   |---|---|
   | `deployer <dépôt git> [branche]` | clone ou met à jour un script dans `resources/[test]/`, l'ajoute à `test.cfg`, le (re)démarre |
   | `retirer <script>` | l'arrête et le retire de `test.cfg` (le dossier est conservé) |
   | `base-reference` / `restaurer-reference` | sauvegarder / restaurer la base de référence |
   | `logs [script]` | dernières lignes de la console serveur, filtrées par ressource |
   | `etat` | ressources démarrées, joueurs connectés, mémoire / CPU du serveur |
7. **Accès aux dépôts privés** : connexion GitHub sur le VPS (code à valider sur ton téléphone),
   en lecture seule, pour que `deployer` puisse cloner tes scripts.

## Organisation des scripts testés

- **Qbox de base** (recette txAdmin) : jamais modifié ; c'est la référence commune.
- **Scripts testés** : chacun dans `resources/[test]/<nom>`, venant de son dépôt git (une branche par
  essai si besoin). La liste des scripts actifs est dans `test.cfg` (inclus par `server.cfg`) :
  activer / désactiver un script = une ligne.
- **Un script à la fois** de préférence, ou seulement les scripts qui doivent interagir (ex. un garage
  et un script de persistance), pour savoir à qui attribuer un bug ou un coût resmon.
- **Prérequis propres à un script** (ACE, convars, tables SQL) : ajoutés dans `test.cfg` avec un
  commentaire au nom du script, retirés avec lui.
- **Configuration du serveur versionnée** : `server.cfg`, `test.cfg` et `outils/` dans un petit dépôt
  privé dédié (ex. `serveur-test`), pour retrouver l'historique des changements. Jamais de secret
  dedans (clé Cfx.re, mots de passe : uniquement sur le VPS).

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

## Étape 6 — Déroulé d'une campagne de test (pour n'importe quel script)

1. Tu me dis quel script (dépôt, branche) et ce qu'il faut vérifier.
2. Je restaure la base de référence si besoin, je déploie le script, je vérifie qu'il démarre sans
   erreur et je relève son coût au repos.
3. Je prépare la liste des tests (celle du dépôt s'il en a une, sinon je l'écris) ; tes collaborateurs
   la déroulent en jeu, à plusieurs pour ce qui est multijoueur.
4. Je lis les logs serveur, je corrige dans le dépôt du script, je redéploie ; on reteste.
5. Fin de campagne : bilan (bugs, resmon, points restants), script retiré ou gardé pour la suite.

Exemple : pour `qbx_persistence`, la liste est `TESTS.md` (sections numérotées puis A, B, C) et les
points `À VÉRIFIER` de son README ; la mesure resmon réelle va dans son `docs/RESMON.md`.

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
