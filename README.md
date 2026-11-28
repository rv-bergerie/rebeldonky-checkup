# Rebel Donky — Check-up PC (script Linux)

Ce dépôt contient le script `agent.sh` du **Check-up PC** de [rebeldonky.fr](https://rebeldonky.fr) :
exactement le même fichier que celui servi à l'adresse
<https://rebeldonky.fr/checkup/agent.sh>.

Il est publié ici pour que chacun puisse le lire, le vérifier et suivre ses changements
avant de le lancer sur son ordinateur.

## À quoi ça sert

Le script fait un bilan de santé de ton PC Linux : espace disque, santé et température
des disques, mémoire, processeur, mises à jour en attente, dernière sauvegarde,
imprimantes, etc. Il envoie ces informations techniques à ton compte Rebel Donky, qui
calcule une note sur 100 et affiche des conseils.

Le script **ne fait que lire** : il n'installe rien, ne modifie rien, ne supprime rien.

Distributions prises en charge : Debian, Ubuntu, Linux Mint, Fedora, Arch et ses dérivées
(Manjaro, EndeavourOS, CachyOS…). Sur les autres, le bilan fonctionne sans le suivi des
mises à jour.

## Données envoyées (liste exacte, vérifiée dans le script)

- **Ton PC** : nom de la machine, distribution et sa famille (ex. « ubuntu debian »), noyau,
  bureau (KDE, GNOME…) et sa version, Wayland ou X11.
- **Matériel** : marque et modèle, carte mère, version et date du BIOS, processeur, carte
  graphique, résolution d'écran (X11 seulement), barrettes de RAM (emplacement, taille,
  type, vitesse), nom, modèle et taille des disques.
- **Santé** : espace utilisé par point de montage (`/`, `/home`, disques externes…, ton
  nom d'utilisateur y est remplacé par `[utilisateur]` avant l'envoi, par exemple
  `/media/[utilisateur]/Disque`), état SMART, secteurs réalloués, température, usure et
  heures de fonctionnement des disques, RAM et swap utilisées, charge et température du
  processeur, nombre de cœurs, usure de la batterie.
- **Entretien** : nombre de mises à jour en attente (AUR compris), redémarrage nécessaire
  ou non, date de la dernière sauvegarde Timeshift ou Snapper (et si elle est sur le même
  disque que le système), nom des services en échec, nombre d'erreurs système du jour
  (seulement des nombres), espace utilisé par Docker et nombre d'images Docker inutilisées.
- **Périphériques** : service d'impression actif ou non, imprimante par défaut, imprimantes
  installées (nom, modèle, état, codes d'alerte techniques comme `media-empty-error`,
  niveaux d'encre, nombre de documents en attente), appareils USB branchés (nom et
  identifiant fabricant:produit), Bluetooth allumé ou non et **nombre** d'appareils
  appairés, outils d'installation présents (yay, paru, Flatpak, Snap).
- **Fonctionnement du scan** : liste des mesures qui n'ont pas pu être faites, avec la
  raison (outil absent, droits refusés…).

## Jamais collecté

- aucun mot de passe (celui de `sudo` est tapé dans `sudo`, le script ne le voit pas) ;
- aucun de tes fichiers personnels ;
- aucun numéro de série ;
- aucune adresse MAC, aucune adresse d'imprimante ;
- aucun nom d'appareil Bluetooth (seulement leur nombre) ;
- ton nom d'utilisateur Linux est masqué dans les chemins (`/media/[utilisateur]/…`) ;
- aucun texte du journal système (seulement des nombres).

## Pourquoi `sudo` ?

Seulement pour deux commandes de lecture :

- `smartctl -H -A /dev/<disque>` : santé des disques (SMART) ;
- `dmidecode -t memory` : détail des barrettes de RAM.

Tout le reste tourne avec ton compte normal. Si tu refuses `sudo`, le bilan se fait quand
même, sans ces deux parties.

## Lire le script avant de l'exécuter

Ne lance jamais un script trouvé sur Internet sans savoir ce qu'il fait. Pour le lire :

- dans ce dépôt : ouvre le fichier [`agent.sh`](agent.sh) ;
- ou dans ton navigateur : <https://rebeldonky.fr/checkup/agent.sh> (il s'affiche en texte) ;
- ou dans le terminal :

```bash
curl -sSL https://rebeldonky.fr/checkup/agent.sh | less
```

(touche `q` pour quitter `less`).

## Vérifier l'empreinte SHA-256

L'empreinte prouve que le fichier téléchargé est exactement celui publié ici.

```bash
curl -sSLO https://rebeldonky.fr/checkup/agent.sh
sha256sum agent.sh
```

Le résultat doit être identique à la ligne du fichier [`SHA256SUMS`](SHA256SUMS). Si tu as
cloné ce dépôt, tu peux aussi lancer :

```bash
sha256sum -c SHA256SUMS
```

qui doit répondre `agent.sh: OK` (ou `agent.sh: Réussi` sur un système en français).

La page Check-up du site propose aussi une **commande prudente** qui télécharge le script,
vérifie son empreinte et ne le lance que si elle correspond.

## Effacer la commande de l'historique du terminal

La commande que tu colles contient ton token personnel (valable 90 jours, il sert seulement
à envoyer un scan sur ton compte). Elle reste dans l'historique du terminal. Pour l'effacer
(Bash) :

```bash
history | grep checkup
```

repère le numéro au début de la ligne, puis (remplace `123` par ce numéro) :

```bash
history -d 123 && history -w
```

Astuce : avec Bash, une commande qui commence par **une espace** n'est en général pas
enregistrée dans l'historique (réglage `HISTCONTROL=ignorespace` ou `ignoreboth`, actif
par défaut sur Ubuntu et Mint).

Si tu as un doute, régénère ton token depuis la page Check-up : l'ancien est aussitôt désactivé.

## Signaler un problème de sécurité

Voir [SECURITY.md](SECURITY.md).

## Licence

Licence MIT (voir [LICENSE](LICENSE)) : elle concerne uniquement le script `agent.sh`
et les fichiers de ce dépôt, pas le site rebeldonky.fr.
