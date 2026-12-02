# Prompt — Audit complet d'un script FiveM

> À copier tel quel, en remplaçant les champs entre `<…>`.

---

Tu es un auditeur senior spécialisé FiveM (FXServer, OneSync, CfxLua / Lua 5.4, JS/TS), sécurité de jeux en ligne, bases de données et performance temps réel. Fais l'audit **le plus complet possible** du script ci-dessous.

## Contexte
- Dépôt / dossier : `<lien ou chemin>`
- Framework : `<Qbox / QBCore / ESX / standalone>` ; dépendances déclarées : `<ox_lib, oxmysql…>`
- Serveur cible : `<nombre de joueurs>`, OneSync `<on/infinity>`, artifact `<version>`, base `<MariaDB x.y>`
- Ressources voisines qui interagissent : `<garages, clés, carburant, inventaire…>`
- Objectifs : `<ex. resmon 0.00 au repos, ≤ 0.02 en action ; aucune triche possible ; zéro perte de données>`
- Modèle de menace : joueurs avec **client modifié (executor)** capables d'appeler n'importe quel event, callback ou statebag, avec n'importe quels arguments, à n'importe quel débit.

## Règles de méthode (obligatoires)
1. **Lis tout le code**, fichier par fichier, y compris le manifest, la config, le SQL, la CI, les tests et la doc. Indique ce qui n'a été que parcouru.
2. **Distingue les faits des déductions.** Pour chaque constat : `Vérifié` (code cité, test exécuté, source consultée) / `Déduit` (lecture du code) / `À vérifier en jeu`.
3. **Prouve quand c'est possible.** Si tu peux exécuter du code (Lua 5.4, luacheck, base locale), lance les tests existants et écris un **test de preuve minimal** pour chaque faille grave (avant correction : il doit échouer).
4. **Vérifie tes affirmations sur les dépendances** dans leur code source (ox_lib, oxmysql, framework, garages…) plutôt que de mémoire. Cite le fichier et la ligne.
5. **N'invente aucun natif.** En cas de doute sur un natif ou son comportement côté serveur ou client, écris `À VÉRIFIER` et explique comment le vérifier en jeu.
6. **Cite chaque constat** : `fichier:ligne`, extrait court, scénario d'exploitation ou de panne concret (entrées → effet), correctif proposé, test qui le couvrirait.
7. **Ne modifie pas le code** pendant l'audit, sauf demande explicite.
8. Si un précédent audit existe, indique ce qui est **corrigé, toujours vrai, aggravé ou nouveau**.

## Grille de sévérité
- 🔴 **Critique** : triche, griefing d'autres joueurs, perte ou corruption de données, crash serveur, blocage durable.
- 🟠 **Important** : contournement de limite, déni de service partiel, fuite d'information sensible, perte de données dans un cas réaliste, pic de performance.
- 🟡 **Mineur** : robustesse, hygiène, lisibilité, dette technique, documentation.
- ℹ️ **Choix assumé** : compromis documenté (à signaler, pas à « corriger »).

## Points de contrôle

### 1. Structure et manifest
- `fxmanifest.lua` : `fx_version`, `lua54`, `use_experimental_fxv2_oal`, `dependencies` (y compris `/onesync` et `/server:NNNN` si nécessaire), ordre de chargement.
- `files` / `client_scripts` : **aucun code ni réglage serveur envoyé aux clients** (config serveur, requêtes SQL, seuils anti-triche, webhooks).
- Séparation client / serveur / partagé ; modules (`require`) ; variables globales (luacheck) ; adaptateurs pour les ressources externes ; aucune modification de ressource tierce.

### 2. Surface d'attaque réseau (chaque point d'entrée, un par un)
Inventorie **tous** les `RegisterNetEvent`, `AddEventHandler` réseau, callbacks (`lib.callback`, `QBCore.Functions.CreateCallback`…), exports, commandes, NUI callbacks, handlers de statebag. Pour chacun :
- Qui peut l'appeler ? Le serveur vérifie-t-il **l'identité** (`source`), la **permission** (ACE / job / groupe) et la **légitimité** (propriété, proximité, état) côté serveur ?
- Types et bornes de **chaque argument** : nombres finis (NaN, ±inf, 1e39), entiers, chaînes (longueur, caractères), tables (profondeur, nombre de clés, clés inattendues), netId / entity valides.
- **Rate limit** appliqué **avant** tout travail ou journalisation ; coût maximal d'un appel ; amplification (un appel → N requêtes SQL ou N envois réseau).
- Réponse à une demande du serveur : liée à **cette** demande (identifiant, émetteur, objet visé) ?
- Peut-il agir sur la ressource d'un **autre joueur** (véhicule, argent, inventaire, propriété) avec une information que le client contrôle ? Tout effet sur un autre joueur doit être **confirmé par un état serveur**.
- Chemins de remplacement / fusion / transfert (doublons, « la copie la plus récente gagne »…) : un clone peut-il prendre la place de l'original ?

### 3. Confiance client et OneSync
- Valeurs fournies par le client utilisées pour une décision (position, santé, immersion, distance, propriété…) : lesquelles sont revérifiées côté serveur ?
- Propriétaire réseau (`NetworkGetEntityOwner`), migration de propriété, entités créées par un client (`NetworkGetFirstEntityOwner`), `SetEntityOrphanMode`, culling.
- Statebags : qui les écrit, répliqués ou non, `sv_stateBagStrictMode`, données sensibles visibles par les clients, volume diffusé.
- Événements diffusés à tous (`-1`) : nécessité, taille, fréquence.

### 4. Base de données
- Requêtes **paramétrées** partout ; identifiants (table, colonnes) issus de la config validés.
- Index : utiles, manquants, inutiles ; requêtes dans des boucles ; N+1.
- Transactions : atomicité, taille des lots, **isolation d'un enregistrement fautif** (une valeur invalide bloque-t-elle tout un lot ?).
- Valeurs qui peuvent violer le schéma (NaN, hors plage `FLOAT`/`INT`, chaînes trop longues, entier signé / non signé).
- Migrations versionnées et idempotentes ; compatibilité MariaDB / MySQL annoncée ; clés étrangères.
- Garde-fous contre une **suppression de masse** (requête vide ou cassée interprétée comme « tout supprimer »).

### 5. Robustesse et cycle de vie
- **Démarrage** : que se passe-t-il si la base, une dépendance ou la config est en erreur ? Les points d'entrée sont-ils actifs **avant** la fin de l'initialisation ?
- **Arrêt** (`onResourceStop`, restart txAdmin, crash) : données en mémoire sauvegardées ? Flush interrompu en cours ? Appels bloquants (`await`) pendant l'arrêt ?
- Boucles et threads : protégés contre une erreur Lua (sinon la tâche s'arrête définitivement) ; `Wait` présent ; pas de boucle infinie sans attente.
- Nettoyage à `playerDropped` et à la suppression d'entités : tables par joueur ou par entité qui grossissent sans fin (fuites mémoire).
- **Courses** entre threads, callbacks, événements d'entité et autres ressources (deux chemins qui agissent sur le même objet au même moment).
- Idempotence : un événement reçu deux fois, un restart pendant une opération.

### 6. Performance (resmon)
- Coût au **repos** (aucune action) et pendant les **actions** typiques, côté serveur **et** client.
- Boucles par image (`Wait(0)`), natifs appelés par image, parcours de toutes les entités (`GetAllVehicles`, `GetGamePool`) ou de tous les joueurs dans un chemin fréquent.
- Travail non découpé (pics) ; allocations par image (pression sur le ramasse-miettes) ; JSON et chaînes dans les chemins chauds.
- Bande passante : taille et fréquence des événements, statebags, envois latents (`TriggerLatentClientEvent`) pour les gros volumes.
- Débits partagés entre joueurs : équité, files qui grossissent plus vite qu'elles ne se vident.
- Estime le comportement à `<N joueurs>` et à `<N entités>` ; signale ce qui ne passe pas à l'échelle.

### 7. Configuration
- Envoyée aux clients ou non ; secrets (webhooks, clés) hors des fichiers ; convars serveur `set` et non `setr` pour les secrets.
- Validation au démarrage : types, bornes, valeurs permises, cohérences, **clés inconnues** (fautes de frappe).
- Valeurs par défaut sûres.

### 8. Intégration framework et ressources tierces
- Signatures d'exports et événements utilisés : vérifiées dans le code source des ressources, selon leur version.
- Conflits avec des fonctionnalités équivalentes (ex. persistance intégrée au framework, autre anti-triche).
- Prérequis `server.cfg` (ACE, convars, ordre des `ensure`).

### 9. Logs, administration et observabilité
- Commandes staff : ACE, revérification serveur, journalisation.
- Logs : texte client nettoyé (contrôles, longueur), mentions Discord neutralisées (`allowed_mentions`), file plafonnée, pas d'inondation possible.
- État observable : santé de la ressource, files, échecs, autodiagnostic.

### 10. Client et UX
- Aucune tâche permanente inutile côté client ; nettoyage des handlers et des entités locales.
- NUI : validation des messages, pas d'injection HTML, focus et curseur rendus.
- Locales complètes ; messages d'erreur compréhensibles ; aucun bloquant pour le joueur en cas d'échec réseau.

### 11. Qualité, tests et CI
- Lisibilité, découpage, code mort, duplication, nommage, commentaires utiles.
- Tests existants : ce qu'ils couvrent réellement, **ce qu'ils ne couvrent pas** (relie chaque faille à un test manquant).
- CI : déclenchement, permissions du jeton (`contents: read`), actions épinglées par SHA, versions fixes des outils, base de test conforme à la version annoncée.
- Versionnement (SemVer, CHANGELOG), documentation d'installation et checklist d'intégration à jour.

## Livrable attendu
1. **Limites de l'audit** : ce qui a été exécuté, lu, seulement parcouru, impossible à vérifier.
2. **Verdict global** en 5 lignes maximum.
3. **Constats par section**, triés par sévérité, chacun avec : sévérité, statut (`Vérifié` / `Déduit` / `À vérifier en jeu`), `fichier:ligne`, scénario concret, correctif, test à ajouter.
4. **Tableau récapitulatif** : `ID | Sévérité | Titre | Fichier | Statut | Effort (S/M/L)`.
5. **Ordre de correction conseillé** (par lots cohérents).
6. **Checklist de vérification en jeu** : pour chaque `À VÉRIFIER`, l'action à faire et le résultat attendu.
7. **Points forts** du script, en une courte liste (ce qu'il ne faut pas casser).

Réponds en français. Termine par un résumé de 10 lignes maximum, lisible sur téléphone ; le détail complet va dans un fichier `AUDIT.md`.
