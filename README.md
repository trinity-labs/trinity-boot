# TRINITY Boot Artifacts

## Scripts de maintenance

`scripts/update-kernel.sh` conserve le contrôleur x86_64 de TRINITY-LABS.
`scripts/update-boot.sh` sélectionne le profil correspondant à l'architecture
de la machine. Le profil ARM est limité à la Radxa Zero 3W / OSC-R50.
Les scripts x86 proviennent de LABS (construction) et EDGE (récupération),
sans modification de leur comportement. Aucun script ARM ne flashe un
chargeur ou ne formate un disque pendant une mise à jour normale.

### ARM : préparation et publication sur LABS

Depuis le 26 décembre, LABS exécute `update-kernel.sh --arch aarch64 prepare`
à 03 h 15 (heure locale). Cette étape suit linux-lts 7.3 sur Alpine 3.25,
récupère les APK ARM signés et reconstruit les cinq modules externes.
Elle exige dans le répertoire OSC de LABS la référence 7.3.10 sous
`source/` et sous `toolchain/` le DTB Alpine de référence `base.dtb`,
les sources adaptées `aic8800/` et `usb-network/` et le système de compilation
`host/` avec GCC aarch64-none-elf. Un changement du DTB amont arrête la préparation.
Le résultat signé attend un essai matériel avant publication.

Pour la première carte, transférer le répertoire signé sur DATA, puis lancer
`update-boot.sh check --bundle CHEMIN` et `update-boot.sh apply --bundle CHEMIN`.
Après redémarrage et validation, produire le reçu et publier comme indiqué
ci-dessous. À 05 h 15 (heure locale), OSC contrôle les publications sans
déclencher de redémarrage. Le 7.3.11 a été construit par étapes sur LABS
et validé sur OSC avec le 7.3.10 en secours.

```sh
update-kernel.sh --arch aarch64 build \
  --from-boot /mnt/DATA-LABS/trinity-kernel/osc-r50/source \
  --output /mnt/DATA-LABS/trinity-kernel/osc-r50/kernel-7.3.10-0-lts-r1 \
  --kernel 7.3.10-0-lts --alpine 3.25.1 --revision 1 \
  --signing-key /root/.config/trinity-boot/osc-boot.key
```

Le dossier d'entrée contient quatre fichiers déjà préparés pour la carte :
`Image`, `initramfs-alpine-data`, `modloop-lts`, `osc-r50.dtb`.
Cette commande **assemble et signe ces fichiers ; elle ne compile pas Linux
ni les pilotes AIC8800**. Pour une nouvelle version du noyau, ces pilotes
externes doivent d'abord être reconstruits pour cette version exacte.
Réutiliser ceux de l'ancien noyau est refusé. La première version publiée
reprend l'ensemble ARM déjà utilisé sur OSC, pas un nouveau noyau amont.

La construction contrôle l'en-tête ARM64, la version du noyau, le modèle du
DTB, la découverte Alpine native des archives LBU et des dépôts de démarrage,
les modules eMMC/XFS/FAT/squashfs/watchdog dans l'initramfs, les trois modules
AIC8800 et les modules USB supplémentaires dans le modloop, ainsi que leur
compatibilité binaire avec le noyau. La clé de signature privée reste sur LABS.
Seule la clé publique est présente dans ce dépôt et sur OSC.

Après installation d'essai et redémarrage réussi sur OSC :

```sh
update-boot.sh attest --bundle /var/lib/trinity/osc-boot/downloads/kernel-osc-r50-aarch64-7.3.10-0-lts-r1 \
  --output /var/lib/trinity/osc-boot/receipt.json
```

Le reçu est rapatrié sur LABS, puis la publication exige ce reçu correspondant
au manifeste exact et un commit Git explicite :

```sh
update-kernel.sh --arch aarch64 publish \
  --bundle /mnt/DATA-LABS/trinity-kernel/osc-r50/kernel-7.3.10-0-lts-r1 \
  --public-key /root/.config/trinity-boot/osc-boot.pub \
  --receipt /mnt/DATA-LABS/trinity-kernel/osc-r50/receipt.json \
  --commit COMMIT_GIT_VERIFIE
```

La publication commence en brouillon. Tous les fichiers sont ensuite
retéléchargés et contrôlés avant publication. Elle ne remplace jamais une
version existante et ne modifie pas le marqueur GitHub « latest » des versions
Xen. Les reçus internes, identifiants de démarrage et configurations privées
ne sont pas publiés comme assets.

### OSC : réception, essai et retour arrière

```sh
update-boot.sh check
update-boot.sh apply
update-boot.sh validate
update-boot.sh rollback
```

- `check` récupère une version ARM publiée pour la même version Alpine,
  vérifie la signature et les empreintes, puis expose son état. Sans argument,
  le script exécute ce contrôle. Il ne redémarre jamais la machine.
- `apply` prépare la candidate sur BOOT, sauvegarde LBU, vérifie les copies,
  prépare `previous.conf`, puis change le choix de démarrage en dernier.
  Un redémarrage est nécessaire pour essayer la candidate.
- `validate` est appelé par OpenRC. Il vérifie le nouveau démarrage, le noyau,
  les fichiers sélectionnés, le modloop réellement indiqué au noyau, les
  montages data-disk, la présence Wi-Fi/Bluetooth et la configuration SSH.
  Cela ne prouve pas une connexion Internet, un appairage ou une image HDMI.
- `rollback` rétablit manuellement l'ancien choix, sans redémarrage implicite.

`--bundle DOSSIER` permet de vérifier/appliquer un paquet local avec les mêmes
contrôles : c'est aussi l'entrée prévue pour un futur transfert par la PWA.
Le transfert PWA n'est pas implémenté dans ce dépôt.

Le système conserve la génération courante et sa précédente version correcte.
La copie candidate est complète avant de changer le sélecteur. Les générations
devenues inutiles ne sont retirées qu'après validation ; les anciens fichiers
initiaux sont d'abord sauvegardés sur DATA. Si l'espace manque, le script
s'arrête au lieu d'effacer la version fonctionnelle. Une candidate rejetée
n'est pas retentée automatiquement : publier une révision corrigée.

### Retour automatique dans U-Boot

Le chargeur doit disposer de `sysboot`, du compteur de démarrages sur FAT et
du watchdog. Après deux tentatives non validées, `altbootcmd` charge
`/extlinux/previous.conf` sur l'eMMC. Un échec de chargement normal tente aussi
cette configuration avant la SD puis le secours USB. La ligne noyau contient
alors `osc_boot=rollback`.

OpenRC reconnaît ce marqueur, contrôle l'ancienne génération, rétablit son
sélecteur comme démarrage normal et marque la candidate comme rejetée.
`osc-r50-boot-success` remet le compteur à zéro seulement après cette étape.
Le watchdog assure le redémarrage si Linux ne termine pas le démarrage.
La validation du noyau ne dépend pas de LIVI : l'affichage attend déjà
`osc-r50-boot-success`, et la dépendance inverse créerait une boucle.

Les fichiers et montages restent ceux d'Alpine data-disk :
`apks/aarch64`, `apks/.boot_repository`, découverte automatique de l'apkovl,
racine en RAM, ROOT XFS pour LBU/cache et DATA XFS pour les données.
La mise à jour du noyau ne modifie ni les APK installés, ni le firmware U-Boot,
ni le partitionnement. Un changement de version Alpine exige un chantier
distinct de cohérence des paquets et du cache hors réseau.

Le chargeur de référence est construit depuis U-Boot
`5508406582f6f7120dce0c4b3059819a41788db2`, avec rkbin
`3e288fe814e059dd06833495f845cab04ac20a5c`. Le script
`scripts/profiles/osc-r50/build-uboot.sh` attend l'arborescence préparée
`sources/u-boot`, `sources/rkbin` et la chaîne `aarch64-none-elf-`.
Son installation initiale sur eMMC est une opération séparée, avec sauvegarde
de la zone réservée et relecture intégrale. Le profil vérifie ensuite
l'empreinte du chargeur installé avant d'autoriser une candidate.

### Comprendre le code et les commandes

Les deux petits scripts shell choisissent le profil et transmettent les
arguments. Le code x86 reste isolé dans `profiles/x86_64` : les particularités
Xen, les ISO et les noyaux x86 ne peuvent pas atteindre OSC.

Dans `profiles/osc-r50/update.py` :

1. `audit_build` inspecte les fichiers de démarrage et les modules sans les
   exécuter. `build` copie le jeu validé et signe son inventaire avec OpenSSL.
2. `manifest` vérifie la signature et impose une liste fermée de quatre noms,
   une architecture et un modèle. `verify_files` compare tailles et empreintes.
3. `remote_bundle` choisit une publication compatible ; `fetch` télécharge
   dans un fichier temporaire, avec une taille maximale. Un fichier incomplet
   n'est jamais installé. Un fichier complet déjà vérifié n'est pas repris.
4. `host_check` refuse un autre matériel ou des montages incompatibles.
   `writable` rend un volume temporairement inscriptible et le remet dans son
   état initial, y compris si une opération échoue.
5. `apply` écrit les gros fichiers avant le sélecteur. `atomic` synchronise
   les écritures puis renomme le fichier temporaire ; `pending.json` garde
   l'ancien sélecteur et les empreintes nécessaires au contrôle de secours.
6. `validate` distingue la candidate de l'ancienne version par un marqueur
   transmis par U-Boot. Le succès promeut la candidate ; le secours rétablit
   l'ancienne et conserve un compte rendu de rejet.
7. `retire_obsolete` libère les anciens fichiers seulement après validation.
   Un échec de nettoyage est signalé sans transformer un démarrage correct
   en boucle de redémarrages.

Python et OpenSSL sont lancés uniquement pendant ces opérations. Aucun
programme supplémentaire ne tourne en permanence. Les téléchargements et
états résident sur DATA, pas dans la racine en RAM. BOOT et ROOT reviennent
en lecture seule après chaque opération.

Tests locaux : `python3 -m unittest discover -s tests -v` et
`shellcheck scripts/update-*.sh scripts/profiles/osc-r50/build-uboot.sh`.
