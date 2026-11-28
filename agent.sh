#!/usr/bin/env bash
# ================================================================
#  RebelDonky — Check-up PC — script agent (Linux uniquement)
#  Usage : curl -sSL https://rebeldonky.fr/checkup/agent.sh | bash -s -- TOKEN
# ================================================================
set -u

# Langue neutre pour toutes les commandes : sur un PC en français, certains
# outils (mawk sous Mint/Ubuntu, lsblk, lscpu, uptime...) écrivent les nombres
# avec une virgule ("7,7") ou traduisent leurs libellés, ce qui cassait le JSON
# envoyé au serveur ("JSON invalide") ou faussait la lecture des valeurs.
export LC_ALL=C

API_URL="https://rebeldonky.fr/api/checkup/submit.php"
TOKEN="${1:-}"

if [ -z "$TOKEN" ]; then
    echo "Erreur : token manquant. Génère ta commande depuis le dashboard RebelDonky." >&2
    exit 1
fi

CATEGORIES_MANQUANTES=()
SCAN_PARTIEL="false"
# Mesures qui n'ont pas pu être faites : clé de la mesure -> code de la raison.
# Le serveur transforme le code en phrase lisible (avec la commande d'installation).
declare -A MESURES_ABSENTES=()

step() { echo "-> $1"; }

# ----------------------------------------------------------------
#  Usure d'un disque, à partir de la sortie "smartctl -H -A" déjà lue.
#  $1 = sortie smartctl, $2 = rotational (1 = disque dur, 0 = SSD/NVMe, vide = inconnu)
#  Écrit les champs JSON à ajouter (commençant par une virgule), ou rien.
#    - NVMe     : "Percentage Used" + "Power On Hours" (ex : "1,250" -> 1250)
#    - SSD SATA : 100 - valeur normalisée de l'attribut d'usure (cette valeur
#                 indique la vie RESTANTE, 100 = neuf) + Power_On_Hours
#    - Disque dur : heures seulement (les secteurs réalloués sont déjà envoyés)
# ----------------------------------------------------------------
champs_usure_disque() {
    local out="$1" rotational="$2" type="" usure="" heures=""
    if echo "$out" | grep -q '^Percentage Used:'; then
        type="nvme"
        usure=$(echo "$out" | awk -F: '/^Percentage Used:/{gsub(/[^0-9]/,"",$2); print $2; exit}')
        heures=$(echo "$out" | awk -F: '/^Power On Hours:/{gsub(/[^0-9]/,"",$2); print $2; exit}')
    else
        if [ "$rotational" = "1" ]; then type="hdd"; elif [ "$rotational" = "0" ]; then type="ssd"; fi
        # Colonne 10 = valeur brute ("12345" ou "12345h+12m+05.123s") : on garde les chiffres du début
        heures=$(echo "$out" | awk '$2=="Power_On_Hours"{v=$10; sub(/[^0-9].*/,"",v); print v; exit}')
        if [ "$type" != "hdd" ]; then
            # Colonne 4 = valeur normalisée (vie restante, 100 = neuf)
            restant=$(echo "$out" | awk '$2 ~ /^(Wear_Leveling_Count|Percent_Lifetime_Remain|Media_Wearout_Indicator|SSD_Life_Left|Remaining_Lifetime_Perc|Percent_Life_Remaining|Wearout_Indicator)$/ {print $4+0; exit}')
            if [[ "$restant" =~ ^[0-9]+$ ]] && [ "$restant" -le 100 ]; then
                usure=$((100 - restant))
            fi
        fi
    fi
    [ -n "$type" ] && printf ',"type":"%s"' "$type"
    [[ "$usure" =~ ^[0-9]+$ ]] && [ "$usure" -le 255 ] && printf ',"usure_pct":%s' "$usure"
    [[ "$heures" =~ ^[0-9]+$ ]] && printf ',"heures":%s' "$heures"
    return 0
}

# ----------------------------------------------------------------
#  Échappement JSON minimal (pas de dépendance à jq)
# ----------------------------------------------------------------
json_str() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\t'/\\t}"
    # Tout autre caractère de contrôle (\r, \x00-\x1f) est interdit en JSON
    s="$(printf '%s' "$s" | tr -d '\000-\037')"
    printf '%s' "$s"
}

# ----------------------------------------------------------------
#  Nom d'utilisateur Linux masqué dans un point de montage, AVANT l'envoi
#  (28/11/2026) — même règle que celle du site pour Banana :
#    /home/norbert[/…]             -> /home/[utilisateur][/…]
#    /media/norbert/Disque         -> /media/[utilisateur]/Disque
#    /run/media/norbert/Disque     -> /run/media/[utilisateur]/Disque
#  /home seul, /media/data seul (sans sous-dossier) ne sont pas touchés.
# ----------------------------------------------------------------
masquer_utilisateur() {
    local c="$1"
    if [[ "$c" =~ ^(/run/media|/media)/[^/]+(/.*)$ ]]; then
        c="${BASH_REMATCH[1]}/[utilisateur]${BASH_REMATCH[2]}"
    elif [[ "$c" =~ ^/home/[^/]+(/.*)?$ ]]; then
        c="/home/[utilisateur]${BASH_REMATCH[1]}"
    fi
    printf '%s' "$c"
}

# ================================================================
#  1. DÉTECTION DE LA DISTRO
# ================================================================
step "Détection de la distribution..."
DISTRO="inconnue"
DISTRO_LIKE=""
if [ -f /etc/os-release ]; then
    . /etc/os-release
    DISTRO="${ID:-inconnue}"
    # ID_LIKE = famille(s) parente(s), ex : "arch" pour EndeavourOS,
    # "ubuntu debian" pour Mint. Sert au serveur à choisir la bonne
    # commande de mise à jour.
    DISTRO_LIKE="${ID_LIKE:-}"
fi
if command -v apt >/dev/null 2>&1; then
    PKG="apt"
elif command -v dnf >/dev/null 2>&1; then
    PKG="dnf"
elif command -v pacman >/dev/null 2>&1; then
    PKG="pacman"
else
    PKG="inconnu"
fi
HOSTNAME_VAL="$(hostname 2>/dev/null || echo inconnu)"

# ================================================================
#  2. ESPACE DISQUE
# ================================================================
step "Analyse de l'espace disque..."
DISQUE_JSON="[]"
DISQUE_ITEMS=""
while IFS=$'\t' read -r taille pct cible; do
    [ -z "$cible" ] && continue
    pct="${pct%\%}"
    [[ "$pct" =~ ^[0-9]+$ ]] || continue
    total_go=$(awk -v t="$taille" 'BEGIN{printf "%.1f", t/1073741824}')
    item="{\"point_montage\":\"$(json_str "$(masquer_utilisateur "$cible")")\",\"total_go\":$total_go,\"utilise_pct\":$pct}"
    DISQUE_ITEMS="${DISQUE_ITEMS}${DISQUE_ITEMS:+,}$item"
# size et pcent en premier (jamais d'espace dedans), le point de montage en
# dernier et récupéré tel quel avec le "$0" restant : un point de montage
# comme "/media/norbert/Disque Externe" contient un espace et casserait un
# découpage par colonnes naïf (awk '{print $1,$2,$3}').
done < <(df --output=size,pcent,target -x tmpfs -x devtmpfs -x squashfs -x overlay --block-size=1 2>/dev/null | tail -n +2 | awk '{size=$1; pct=$2; $1=""; $2=""; sub(/^[ \t]+/,""); print size"\t"pct"\t"$0}')
[ -n "$DISQUE_ITEMS" ] && DISQUE_JSON="[$DISQUE_ITEMS]"

# ================================================================
#  3. SANTÉ SMART + DÉTAIL RAM (nécessitent les droits root, whitelistés)
# ================================================================
# Les deux seules commandes exécutées avec sudo dans tout le script. On
# demande les droits UNE SEULE FOIS (sudo -v les met en cache ~15 min,
# largement suffisant pour la durée du scan) plutôt que de faire tourner
# tout le script en root — voir addendum "Fiche technique matérielle".
SMART_JSON="[]"
RAM_DETAIL_JSON="[]"
NEED_SUDO="false"
command -v smartctl >/dev/null 2>&1 && NEED_SUDO="true"
command -v dmidecode >/dev/null 2>&1 && NEED_SUDO="true"

if [ "$NEED_SUDO" = "false" ]; then
    echo
    echo "smartctl et dmidecode ne sont pas installés — le check SMART et le"
    echo "détail RAM seront ignorés (scan partiel). Installe smartmontools et"
    echo "dmidecode pour les activer (apt/dnf/pacman selon ta distro)."
    CATEGORIES_MANQUANTES+=("smart")
    MESURES_ABSENTES[temp_disques]="smartctl_absent"
    SCAN_PARTIEL="true"
else
    # Si le script tourne déjà en root (ex : sudo curl ... | bash), pas besoin
    # de repasser par sudo. Sinon on demande les droits une seule fois.
    SUDO_CMD="sudo"
    if [ "$(id -u)" -eq 0 ]; then
        SUDO_CMD=""
    else
        echo
        echo "Ce script a besoin des droits administrateur uniquement pour lire l'état"
        echo "de santé de tes disques (SMART) et le détail de ta RAM. Il ne modifie rien,"
        echo "n'installe rien, et ne lit ni tes fichiers personnels ni tes mots de passe."
        echo "Il envoie à Rebel Donky des informations techniques sur ce PC, dont son nom,"
        echo "les dossiers où sont montés tes disques (sans ton nom d'utilisateur), le nom de"
        echo "tes imprimantes et de tes appareils USB (Bluetooth : seulement le nombre d'appareils)."
        echo "Commandes exécutées : sudo smartctl -H -A /dev/<disque> et sudo dmidecode -t memory"
        echo
    fi

    if [ -z "$SUDO_CMD" ] || sudo -v 2>/dev/null; then
        if command -v smartctl >/dev/null 2>&1; then
            step "Vérification SMART des disques..."
            SMART_ITEMS=""
            TEMP_DISQUE_TROUVEE="non"
            while read -r dev size; do
                # Lecteurs de cartes multi-format (SD/MicroSD/...) sans média inséré :
                # ils apparaissent comme disques de taille 0, smartctl ne peut rien y lire.
                [ "$size" = "0B" ] || [ -z "$size" ] && continue
                device="/dev/$dev"
                # Whitelist stricte : uniquement sdX ou nvmeXnY, jamais interpolé depuis une source externe
                if ! [[ "$device" =~ ^/dev/(sd[a-z]+|nvme[0-9]+n[0-9]+)$ ]]; then
                    continue
                fi
                out="$($SUDO_CMD smartctl -H -A "$device" 2>/dev/null)"
                exit_code=$?
                [ -z "$out" ] && continue
                # Bit 1 (valeur 2) du code retour = smartctl n'a pas pu ouvrir le
                # device. On ignore ce disque plutôt que de risquer une mauvaise
                # lecture (un message d'erreur peut contenir "failed" sans que ce
                # soit un vrai échec SMART).
                if [ $((exit_code & 2)) -ne 0 ]; then
                    continue
                fi
                # On ne regarde QUE la ligne officielle de résultat SMART, jamais
                # tout le texte en vrac (un message d'erreur non lié pourrait
                # contenir accidentellement le mot "failed").
                ligne_sante=$(echo "$out" | grep -i "overall-health")
                sante="UNKNOWN"
                if echo "$ligne_sante" | grep -qi "PASSED"; then sante="PASSED"
                elif echo "$ligne_sante" | grep -qi "FAILED"; then sante="FAILED"
                fi
                realloues=$(echo "$out" | awk '/Reallocated_Sector_Ct|Reallocated_Sector_Count/{print $NF; exit}')
                [[ "$realloues" =~ ^[0-9]+$ ]] || realloues=0
                # Température du disque : ligne "Temperature: 36 Celsius" (NVMe)
                # ou attribut 194 Temperature_Celsius, valeur brute en colonne 10 (SATA).
                temp_disque=$(echo "$out" | awk '/^Temperature:/{print $2; exit}')
                if ! [[ "$temp_disque" =~ ^[0-9]+$ ]]; then
                    temp_disque=$(echo "$out" | awk '$2=="Temperature_Celsius" || $2=="Airflow_Temperature_Cel" {print $10; exit}')
                fi
                champ_temp=""
                if [[ "$temp_disque" =~ ^[0-9]+$ ]] && [ "$temp_disque" -le 130 ]; then
                    champ_temp=",\"temperature_c\":$temp_disque"
                    TEMP_DISQUE_TROUVEE="oui"
                fi
                champ_usure=$(champs_usure_disque "$out" "$(cat "/sys/block/$dev/queue/rotational" 2>/dev/null)")
                item="{\"disque\":\"$(json_str "$device")\",\"sante\":\"$sante\",\"secteurs_realloues\":$realloues$champ_temp$champ_usure}"
                SMART_ITEMS="${SMART_ITEMS}${SMART_ITEMS:+,}$item"
            # Disques réseau (iSCSI, ex : sauvegarde Timeshift sur le NAS) ignorés :
            # ils n'ont pas de santé SMART, c'est le NAS qui surveille ses disques.
            done < <(lsblk -dno NAME,TYPE,SIZE,TRAN 2>/dev/null | awk '$2=="disk" && $4!="iscsi"{print $1, $3}')
            [ -n "$SMART_ITEMS" ] && SMART_JSON="[$SMART_ITEMS]"
            [ "$TEMP_DISQUE_TROUVEE" = "oui" ] || MESURES_ABSENTES[temp_disques]="aucun_capteur"
        else
            echo "smartctl n'est pas installé — le check SMART sera ignoré (scan partiel)."
            echo "  sudo apt install smartmontools     (Debian/Ubuntu)"
            echo "  sudo dnf install smartmontools     (Fedora)"
            echo "  sudo pacman -S smartmontools       (Arch/CachyOS)"
            CATEGORIES_MANQUANTES+=("smart")
            MESURES_ABSENTES[temp_disques]="smartctl_absent"
            SCAN_PARTIEL="true"
        fi

        if command -v dmidecode >/dev/null 2>&1; then
            step "Lecture du détail RAM (dmidecode)..."
            RAM_ITEMS=""
            while IFS='|' read -r locator taille type vitesse; do
                [ -z "$taille" ] && continue
                [ "$taille" = "No Module Installed" ] && continue
                item="{\"emplacement\":\"$(json_str "$locator")\",\"taille\":\"$(json_str "$taille")\",\"type\":\"$(json_str "$type")\",\"vitesse\":\"$(json_str "$vitesse")\"}"
                RAM_ITEMS="${RAM_ITEMS}${RAM_ITEMS:+,}$item"
            done < <($SUDO_CMD dmidecode -t memory 2>/dev/null | awk '
                /^Memory Device$/ { if (size!="") print locator"|"size"|"type"|"speed; locator=""; size=""; type=""; speed="" }
                /^\tLocator:/     { sub(/^\tLocator:[ \t]*/,""); locator=$0 }
                /^\tSize:/        { sub(/^\tSize:[ \t]*/,""); size=$0 }
                /^\tType:/ && !/Error Correction/ { sub(/^\tType:[ \t]*/,""); type=$0 }
                /^\tSpeed:/       { sub(/^\tSpeed:[ \t]*/,""); speed=$0 }
                END { if (size!="") print locator"|"size"|"type"|"speed }
            ')
            [ -n "$RAM_ITEMS" ] && RAM_DETAIL_JSON="[$RAM_ITEMS]"
        fi
    else
        echo "Droits administrateur refusés — le check SMART et le détail RAM seront ignorés (scan partiel)."
        CATEGORIES_MANQUANTES+=("smart")
        MESURES_ABSENTES[temp_disques]="sudo_refuse"
        SCAN_PARTIEL="true"
    fi
fi

# ================================================================
#  4. RAM / SWAP
# ================================================================
step "Analyse de la RAM..."
RAM_JSON="null"
if command -v free >/dev/null 2>&1; then
    read -r ram_total ram_used swap_total swap_used < <(free -b | awk '/^Mem:/{mt=$2;mu=$3} /^Swap:/{st=$2;su=$3} END{print mt,mu,st,su}')
    ram_total_go=$(awk -v t="$ram_total" 'BEGIN{printf "%.1f", t/1073741824}')
    ram_pct=$(awk -v t="$ram_total" -v u="$ram_used" 'BEGIN{ if(t>0) printf "%d", (u/t)*100; else print 0 }')
    swap_pct=0
    if [ "${swap_total:-0}" -gt 0 ] 2>/dev/null; then
        swap_pct=$(awk -v t="$swap_total" -v u="$swap_used" 'BEGIN{ printf "%d", (u/t)*100 }')
    fi
    RAM_JSON="{\"total_go\":$ram_total_go,\"utilise_pct\":$ram_pct,\"swap_utilise_pct\":$swap_pct}"
else
    MESURES_ABSENTES[ram]="commande_absente"
fi

# ================================================================
#  5. CPU
# ================================================================
step "Analyse du CPU..."
CPU_JSON="null"
if command -v nproc >/dev/null 2>&1; then
    coeurs=$(nproc)
    charge=$(uptime | grep -oE 'load average[s]?: [0-9.]+' | grep -oE '[0-9.]+$')
    [ -z "$charge" ] && charge="0"
    CPU_JSON="{\"charge_1min\":$charge,\"coeurs\":$coeurs}"
fi

# ================================================================
#  6. TEMPÉRATURE DU PROCESSEUR
# ================================================================
# Lue directement dans /sys/class/hwmon (ce que "sensors" lit lui-même) :
# fonctionne même sans lm_sensors, tant que le pilote du capteur est chargé.
# On ne garde que les capteurs du processeur (coretemp = Intel, k10temp /
# zenpower = AMD, cpu_thermal = ARM) et uniquement des températures
# (temp*_input) : avant, la valeur max mélangeait Wi-Fi, disque, etc.
step "Lecture de la température du processeur..."
TEMP_JSON="null"
temp_cpu=""
for h in /sys/class/hwmon/hwmon*; do
    [ -r "$h/name" ] || continue
    case "$(cat "$h/name" 2>/dev/null)" in
        coretemp|k10temp|zenpower|cpu_thermal|cpu-thermal) ;;
        *) continue ;;
    esac
    for f in "$h"/temp*_input; do
        [ -r "$f" ] || continue
        v=$(cat "$f" 2>/dev/null)
        [[ "$v" =~ ^-?[0-9]+$ ]] || continue
        v=$((v / 1000))
        # Garde-fou : une valeur hors plage plausible (capteur buggé) est ignorée
        { [ "$v" -ge -20 ] && [ "$v" -le 130 ]; } || continue
        if [ -z "$temp_cpu" ] || [ "$v" -gt "$temp_cpu" ]; then temp_cpu=$v; fi
    done
done
if [ -n "$temp_cpu" ]; then
    TEMP_JSON="{\"cpu_max_c\":$temp_cpu}"
else
    MESURES_ABSENTES[temp_cpu]="aucun_capteur"
fi

# ================================================================
#  7. MISES À JOUR EN ATTENTE
# ================================================================
step "Vérification des mises à jour..."
# nb_updates reste vide si on n'a pas pu compter : le serveur affichera
# "non mesuré" au lieu d'un 0 trompeur.
nb_updates=""
case "$PKG" in
    apt)
        nb_updates=$(apt list --upgradable 2>/dev/null | grep -c upgradable || true)
        ;;
    dnf)
        nb_updates=$(dnf check-update -q 2>/dev/null | grep -c '^[a-zA-Z0-9]' || true)
        ;;
    pacman)
        if command -v checkupdates >/dev/null 2>&1; then
            # checkupdates : code 0 = des mises à jour, 2 = aucune, 1 = échec (réseau...)
            liste_maj="$(checkupdates 2>/dev/null)"
            code_maj=$?
            if [ "$code_maj" -eq 0 ] || [ "$code_maj" -eq 2 ]; then
                nb_updates=$(printf '%s\n' "$liste_maj" | grep -c . || true)
            else
                MESURES_ABSENTES[updates]="echec_verification"
            fi
        else
            MESURES_ABSENTES[updates]="checkupdates_absent"
        fi
        ;;
    *)
        MESURES_ABSENTES[updates]="gestionnaire_inconnu"
        ;;
esac
[[ "$nb_updates" =~ ^[0-9]+$ ]] || nb_updates="null"

# Paquets AUR (Arch et dérivées) : checkupdates ne les voit pas, yay/paru oui.
# yay et paru refusent de tourner en root : on ne les lance qu'en utilisateur normal.
champ_aur=""
if [ "$PKG" = "pacman" ]; then
    assistant=""
    command -v yay  >/dev/null 2>&1 && assistant="yay"
    [ -z "$assistant" ] && command -v paru >/dev/null 2>&1 && assistant="paru"
    if [ -z "$assistant" ]; then
        MESURES_ABSENTES[aur]="aucun_assistant"
    elif [ "$(id -u)" -eq 0 ]; then
        MESURES_ABSENTES[aur]="lance_en_root"
    else
        nb_aur=$(timeout 60 "$assistant" -Qua 2>/dev/null | grep -c . || true)
        if [[ "$nb_aur" =~ ^[0-9]+$ ]]; then
            champ_aur=",\"nb_aur\":$nb_aur"
        else
            MESURES_ABSENTES[aur]="echec_verification"
        fi
    fi
fi
UPDATES_JSON="{\"nb_disponibles\":$nb_updates$champ_aur}"

# ================================================================
#  7b. REDÉMARRAGE NÉCESSAIRE (après une mise à jour)
# ================================================================
step "Vérification du besoin de redémarrage..."
REDEMARRAGE_JSON="null"
case "$PKG" in
    pacman)
        # Arch et dérivées :
        #  1. une mise à jour du noyau supprime le dossier de modules du noyau
        #     en marche -> redémarrer pour utiliser le nouveau noyau ;
        #  2. sinon, glibc installée APRÈS le démarrage du PC -> les programmes
        #     déjà ouverts utilisent encore l'ancienne : redémarrage conseillé.
        #     (date d'installation : %INSTALLDATE% dans la base locale de pacman ;
        #      heure de démarrage : ligne btime de /proc/stat ; lecture seule)
        noyau_actif="$(uname -r)"
        if [ ! -d "/usr/lib/modules/$noyau_actif" ]; then
            REDEMARRAGE_JSON='{"necessaire":true,"cause":"noyau"}'
        else
            REDEMARRAGE_JSON='{"necessaire":false}'
            glibc_desc=$(ls -1d /var/lib/pacman/local/glibc-[0-9]*/desc 2>/dev/null | head -1)
            glibc_install=""
            [ -n "$glibc_desc" ] && glibc_install=$(awk '/^%INSTALLDATE%$/{getline; print; exit}' "$glibc_desc" 2>/dev/null)
            demarrage=$(awk '/^btime /{print $2; exit}' /proc/stat 2>/dev/null)
            if [[ "$glibc_install" =~ ^[0-9]+$ ]] && [[ "$demarrage" =~ ^[0-9]+$ ]] && [ "$glibc_install" -gt "$demarrage" ]; then
                REDEMARRAGE_JSON='{"necessaire":true,"cause":"glibc"}'
            fi
        fi
        ;;
    apt)
        if [ -f /var/run/reboot-required ]; then REDEMARRAGE_JSON='{"necessaire":true}'
        else REDEMARRAGE_JSON='{"necessaire":false}'; fi
        ;;
    dnf)
        if command -v needs-restarting >/dev/null 2>&1; then
            # -r : code 1 = redémarrage nécessaire, 0 = non (lecture seule)
            needs-restarting -r >/dev/null 2>&1
            case $? in
                0) REDEMARRAGE_JSON='{"necessaire":false}' ;;
                1) REDEMARRAGE_JSON='{"necessaire":true}' ;;
                *) MESURES_ABSENTES[redemarrage]="echec_verification" ;;
            esac
        else
            MESURES_ABSENTES[redemarrage]="needs_restarting_absent"
        fi
        ;;
    *)
        MESURES_ABSENTES[redemarrage]="methode_inconnue"
        ;;
esac

# ================================================================
#  7c. DERNIÈRE SAUVEGARDE (Timeshift / Snapper) — LECTURE SEULE
# ================================================================
# On ne lance jamais timeshift ni snapper (timeshift --list monterait le
# disque de sauvegarde) et on n'utilise pas sudo : on lit seulement les
# noms des dossiers d'instantanés quand ils sont accessibles.
step "Recherche de la dernière sauvegarde (lecture seule)..."
SAUVEGARDE_JSON="null"
derniere_epoch=""
derniere_outil=""
derniere_uuid=""
raison_sauvegarde=""
outil_trouve="non"

if command -v timeshift >/dev/null 2>&1 || [ -f /etc/timeshift/timeshift.json ]; then
    outil_trouve="oui"
    uuid_ts=$(grep -o '"backup_device_uuid"[^,]*' /etc/timeshift/timeshift.json 2>/dev/null | grep -oE '[0-9a-fA-F-]{8,}' | head -1)
    dossiers_ts=()
    if [ -n "$uuid_ts" ]; then
        while read -r cible; do
            [ -z "$cible" ] && continue
            cible="${cible%/}"
            dossiers_ts+=("$cible/timeshift/snapshots" "$cible/timeshift-btrfs/snapshots")
        done < <(findmnt -rn -S "UUID=$uuid_ts" -o TARGET 2>/dev/null)
        [ "${#dossiers_ts[@]}" -eq 0 ] && raison_sauvegarde="timeshift_non_monte"
    else
        raison_sauvegarde="timeshift_non_configure"
    fi
    for d in "${dossiers_ts[@]}"; do
        [ -d "$d" ] || continue
        if ! [ -r "$d" ] || ! [ -x "$d" ]; then raison_sauvegarde="timeshift_illisible"; continue; fi
        # Noms de dossiers : 2026-11-15_21-00-00 (heure locale du PC)
        nom=$(ls -1 "$d" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$' | sort | tail -1)
        if [ -n "$nom" ]; then
            e=$(date -d "${nom:0:10} ${nom:11:2}:${nom:14:2}:${nom:17:2}" +%s 2>/dev/null)
            if [[ "$e" =~ ^[0-9]+$ ]] && { [ -z "$derniere_epoch" ] || [ "$e" -gt "$derniere_epoch" ]; }; then
                derniere_epoch=$e; derniere_outil="timeshift"; derniere_uuid="$uuid_ts"
            fi
        elif [ -z "$derniere_epoch" ]; then
            raison_sauvegarde="aucun_instantane"
        fi
    done

    # Journaux de Timeshift (/var/log/timeshift, lisibles sans sudo) : indispensables
    # quand le disque de sauvegarde n'est monté que pendant un instantané (disque
    # externe, disque iSCSI du NAS…). On ne garde que les journaux du disque
    # actuellement choisi (même UUID que dans la configuration) et les instantanés
    # réellement enregistrés (ligne "Tagged snapshot '2026-11-16_11-00-00'").
    # Limite : un instantané fait à la main dans l'interface n'y figure pas.
    if [ -n "$uuid_ts" ] && [ -d /var/log/timeshift ]; then
        nom_journal=""
        for f in /var/log/timeshift/*.log; do
            [ -r "$f" ] || continue
            grep -q "backup_uuid=$uuid_ts" "$f" 2>/dev/null || continue
            n=$(grep -oE "Tagged snapshot '[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}'" "$f" 2>/dev/null \
                | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}' | sort | tail -1)
            if [ -n "$n" ] && { [ -z "$nom_journal" ] || [[ "$n" > "$nom_journal" ]]; }; then nom_journal="$n"; fi
        done
        if [ -n "$nom_journal" ]; then
            e=$(date -d "${nom_journal:0:10} ${nom_journal:11:2}:${nom_journal:14:2}:${nom_journal:17:2}" +%s 2>/dev/null)
            if [[ "$e" =~ ^[0-9]+$ ]] && { [ -z "$derniere_epoch" ] || [ "$e" -gt "$derniere_epoch" ]; }; then
                derniere_epoch=$e; derniere_outil="timeshift"; derniere_uuid="$uuid_ts"
            fi
        fi
    fi
fi

if command -v snapper >/dev/null 2>&1 || [ -d /etc/snapper/configs ]; then
    outil_trouve="oui"
    if [ -d /.snapshots ] && [ -r /.snapshots ] && [ -x /.snapshots ]; then
        # /.snapshots/<numéro>/info.xml contient <date>AAAA-MM-JJ HH:MM:SS</date> (heure UTC)
        num=$(ls -1 /.snapshots 2>/dev/null | grep -E '^[0-9]+$' | sort -n | tail -1)
        date_snap=""
        [ -n "$num" ] && date_snap=$(grep -oE '<date>[^<]+' "/.snapshots/$num/info.xml" 2>/dev/null | head -1 | sed 's/<date>//')
        if [ -n "$date_snap" ]; then
            e=$(date -u -d "$date_snap" +%s 2>/dev/null)
            if [[ "$e" =~ ^[0-9]+$ ]] && { [ -z "$derniere_epoch" ] || [ "$e" -gt "$derniere_epoch" ]; }; then
                derniere_epoch=$e; derniere_outil="snapper"
            fi
        elif [ -z "$derniere_epoch" ] && [ -z "$raison_sauvegarde" ]; then
            raison_sauvegarde="aucun_instantane"
        fi
    elif [ -z "$derniere_epoch" ] && [ -z "$raison_sauvegarde" ]; then
        raison_sauvegarde="snapper_illisible"
    fi
fi

if [ -n "$derniere_epoch" ]; then
    # Les instantanés sont-ils sur le même disque physique que le système ?
    # (dans ce cas, ils ne protègent pas d'une panne de ce disque)
    # Snapper : toujours dans /.snapshots, donc sur le disque du système.
    # Timeshift : disque du périphérique de sauvegarde (UUID) comparé à celui de "/".
    champ_meme_disque=""
    disque_de() { lsblk -srno NAME,TYPE "$1" 2>/dev/null | awk '$2=="disk"{print $1; exit}'; }
    racine_src=$(findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*//')
    disque_racine=""
    [ -n "$racine_src" ] && disque_racine=$(disque_de "$racine_src")
    if [ "$derniere_outil" = "snapper" ]; then
        champ_meme_disque=',"meme_disque":true'
    elif [ -n "${derniere_uuid:-}" ] && [ -n "$disque_racine" ]; then
        dev_sauvegarde=$(lsblk -rno PATH,UUID 2>/dev/null | awk -v u="$derniere_uuid" '$2==u{print $1; exit}')
        disque_sauvegarde=""
        [ -n "$dev_sauvegarde" ] && disque_sauvegarde=$(disque_de "$dev_sauvegarde")
        if [ -n "$disque_sauvegarde" ]; then
            if [ "$disque_sauvegarde" = "$disque_racine" ]; then champ_meme_disque=',"meme_disque":true'
            else champ_meme_disque=',"meme_disque":false'; fi
        fi
    fi
    SAUVEGARDE_JSON="{\"outil\":\"$derniere_outil\",\"date_epoch\":$derniere_epoch$champ_meme_disque}"
elif [ "$outil_trouve" = "non" ]; then
    MESURES_ABSENTES[sauvegarde]="aucun_outil"
else
    MESURES_ABSENTES[sauvegarde]="${raison_sauvegarde:-aucun_instantane}"
fi

# ================================================================
#  8. SERVICES SYSTEMD EN ÉCHEC
# ================================================================
step "Vérification des services systemd..."
SERVICES_JSON="[]"
# Services connus pour échouer en permanence sans indiquer un vrai problème
# (ex : casper-md5check ne concerne que le support d'installation live Ubuntu/Mint,
# il reste listé "failed" une fois le système installé sur disque — faux positif).
SERVICES_IGNORES="casper-md5check.service"
if command -v systemctl >/dev/null 2>&1; then
    SERVICES_ITEMS=""
    while read -r svc; do
        [ -z "$svc" ] && continue
        case " $SERVICES_IGNORES " in *" $svc "*) continue ;; esac
        item="\"$(json_str "$svc")\""
        SERVICES_ITEMS="${SERVICES_ITEMS}${SERVICES_ITEMS:+,}$item"
    # $1 est la puce d'état ("●"), --no-legend ne supprime que l'en-tête/pied de page
    done < <(systemctl --failed --no-legend 2>/dev/null | awk '{print $2}')
    [ -n "$SERVICES_ITEMS" ] && SERVICES_JSON="[$SERVICES_ITEMS]"
else
    MESURES_ABSENTES[services]="commande_absente"
fi

# ================================================================
#  9. ERREURS SYSTÈME DU JOUR (sans second prompt sudo)
# ================================================================
step "Comptage des erreurs système du jour..."
ERREURS_JOUR=0
# Détail : seulement des NOMBRES (aucun texte du journal n'est envoyé au site).
#  - types   : erreurs différentes une fois les chiffres retirés (un message
#              répété 90 fois ne compte qu'une fois) ;
#  - disque / memoire / chaleur : lignes qui signalent un vrai problème matériel.
ERREURS_DETAIL_JSON="null"
if command -v journalctl >/dev/null 2>&1; then
    if out="$(journalctl -p err --since today -q -o cat 2>/dev/null)"; then
        ERREURS_JOUR=$(printf '%s\n' "$out" | grep -c . || true)
        ERR_TYPES=$(printf '%s\n' "$out" | grep . | sed -E 's/0x[0-9a-fA-F]+/N/g; s/[0-9]+/N/g' | sort -u | grep -c . || true)
        ERR_DISQUE=$(printf '%s\n' "$out" | grep -ciE 'I/O error|EXT4-fs error|EXT4-fs \(.*\): .*error|BTRFS (error|critical)|XFS.*(error|corrupt)|blk_update_request|device offline error|critical medium error|Medium Error|nvme.*(timeout|I/O)|ata[0-9.]+:.*(failed command|error:)' || true)
        ERR_MEMOIRE=$(printf '%s\n' "$out" | grep -ciE 'Out of memory|oom-kill|Killed process|Machine check|mce: |EDAC|Hardware Error|memory corruption' || true)
        ERR_CHALEUR=$(printf '%s\n' "$out" | grep -ciE 'critical temperature|temperature above threshold|thermal.*(critical|shutdown)|overheat' || true)
        ERREURS_DETAIL_JSON="{\"lignes\":$ERREURS_JOUR,\"types\":$ERR_TYPES,\"disque\":$ERR_DISQUE,\"memoire\":$ERR_MEMOIRE,\"chaleur\":$ERR_CHALEUR}"
    else
        CATEGORIES_MANQUANTES+=("erreurs_jour")
        SCAN_PARTIEL="true"
        MESURES_ABSENTES[erreurs_jour]="journal_illisible"
    fi
else
    MESURES_ABSENTES[erreurs_jour]="commande_absente"
fi

# ================================================================
#  10. DOCKER
# ================================================================
DOCKER_JSON="null"
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    step "Analyse de Docker..."
    espace_go=$(docker system df --format '{{.Size}}' 2>/dev/null | head -1 | grep -oE '[0-9.]+' | head -1)
    [ -z "$espace_go" ] && espace_go=0
    orphelines=$(docker images -f dangling=true -q 2>/dev/null | wc -l)
    DOCKER_JSON="{\"espace_utilise_go\":$espace_go,\"images_orphelines\":$orphelines}"
fi

# ================================================================
#  11. BATTERIE (usure, si portable)
# ================================================================
BATTERIE_JSON="null"
if command -v upower >/dev/null 2>&1; then
    bat_path=$(upower -e 2>/dev/null | grep -i BAT | head -1)
    if [ -n "$bat_path" ]; then
        step "Analyse de la batterie..."
        info="$(upower -i "$bat_path" 2>/dev/null)"
        full=$(echo "$info" | awk '/energy-full:/{print $2; exit}')
        full_design=$(echo "$info" | awk '/energy-full-design:/{print $2; exit}')
        if [ -n "$full" ] && [ -n "$full_design" ]; then
            usure=$(awk -v f="$full" -v fd="$full_design" 'BEGIN{ if(fd>0) printf "%d", 100-((f/fd)*100); else print 0 }')
            [ "$usure" -lt 0 ] 2>/dev/null && usure=0
            BATTERIE_JSON="{\"usure_pct\":$usure}"
        fi
    fi
fi

# ================================================================
#  12. FICHE TECHNIQUE MATÉRIELLE (aucun sudo requis, hors RAM détaillée)
# ================================================================
step "Récupération de la fiche technique..."

dmi_read() {
    local f="/sys/class/dmi/id/$1"
    [ -r "$f" ] && tr -d '\n' < "$f" 2>/dev/null
}

MARQUE=$(dmi_read sys_vendor)
MODELE=$(dmi_read product_name)
CARTE_MERE_V=$(dmi_read board_vendor)
CARTE_MERE_N=$(dmi_read board_name)
CARTE_MERE="$(echo "$CARTE_MERE_V $CARTE_MERE_N" | sed -E 's/^ +| +$//g')"
BIOS_VERSION=$(dmi_read bios_version)
BIOS_DATE=$(dmi_read bios_date)

CPU_MODELE=""
if command -v lscpu >/dev/null 2>&1; then
    CPU_MODELE=$(lscpu | awk -F: '/^Model name:/{gsub(/^[ \t]+/,"",$2); print $2; exit}')
fi

GPU_MODELE=""
if command -v lspci >/dev/null 2>&1; then
    # Couvre aussi le GPU dédié des portables à graphiques hybrides (Optimus/switchable),
    # qui apparaît souvent en "3D controller" plutôt qu'en "VGA compatible controller".
    # paste -d n'accepte qu'un délimiteur d'un seul caractère (cyclique), pas
    # une chaîne comme " / " — on joint donc les lignes avec awk à la place.
    GPU_MODELE=$(lspci 2>/dev/null | grep -E 'VGA compatible controller|3D controller|Display controller' \
        | sed -E 's/^.*(VGA compatible controller|3D controller|Display controller): //' \
        | awk 'BEGIN{ORS=""} {print (NR>1?" / ":"") $0}')
fi

NOYAU=$(uname -r 2>/dev/null)

# Résolution écran — X11 uniquement ; sous Wayland xrandr n'est pas fiable,
# on omet plutôt que de remonter une valeur fausse.
RESOLUTION_ECRAN="null"
if [ "${XDG_SESSION_TYPE:-}" != "wayland" ] && command -v xrandr >/dev/null 2>&1; then
    res=$(xrandr 2>/dev/null | grep '\*' | awk '{print $1}' | head -1)
    [ -n "$res" ] && RESOLUTION_ECRAN="\"$(json_str "$res")\""
fi

DISQUES_JSON="[]"
if command -v lsblk >/dev/null 2>&1; then
    DISQUES_ITEMS=""
    # MODEL en dernier (comme le point de montage plus haut) : il peut
    # contenir des espaces ("Samsung SSD 990 PRO 1TB") et casserait un
    # découpage par colonnes naïf s'il n'était pas en fin de ligne.
    while read -r nom taille type modele; do
        [ "$type" = "disk" ] || continue
        [ -z "$nom" ] && continue
        # Lecteurs de cartes multi-format sans média inséré (même cas que pour
        # le check SMART plus haut) : taille 0, on ne les liste pas.
        [ "$taille" = "0B" ] && continue
        [ -z "$modele" ] && modele="Inconnu"
        item="{\"nom\":\"$(json_str "$nom")\",\"modele\":\"$(json_str "$modele")\",\"taille\":\"$(json_str "$taille")\"}"
        DISQUES_ITEMS="${DISQUES_ITEMS}${DISQUES_ITEMS:+,}$item"
    done < <(lsblk -o NAME,SIZE,TYPE,MODEL -n 2>/dev/null | awk '{name=$1; size=$2; type=$3; $1="";$2="";$3=""; sub(/^[ \t]+/,""); print name"\t"size"\t"type"\t"$0}')
    [ -n "$DISQUES_ITEMS" ] && DISQUES_JSON="[$DISQUES_ITEMS]"
fi

MATERIEL_JSON="{\"marque\":\"$(json_str "$MARQUE")\",\"modele\":\"$(json_str "$MODELE")\",\"carte_mere\":\"$(json_str "$CARTE_MERE")\",\"bios_version\":\"$(json_str "$BIOS_VERSION")\",\"bios_date\":\"$(json_str "$BIOS_DATE")\",\"cpu_modele\":\"$(json_str "$CPU_MODELE")\",\"gpu_modele\":\"$(json_str "$GPU_MODELE")\",\"resolution_ecran\":$RESOLUTION_ECRAN,\"noyau\":\"$(json_str "$NOYAU")\",\"ram_detail\":$RAM_DETAIL_JSON,\"disques\":$DISQUES_JSON}"

# ================================================================
#  13. BUREAU ET PÉRIPHÉRIQUES (aucun sudo, aucune modification)
#  Le script tourne normalement avec le compte de l'utilisateur (seul curl
#  passe par sudo). S'il a quand même été lancé en root, on lit la session
#  graphique du vrai utilisateur ($SUDO_USER) avec loginctl.
#  Aucun numéro de série, aucune adresse MAC ni adresse d'imprimante envoyés,
#  aucun nom d'appareil Bluetooth (seulement leur nombre).
# ================================================================
step "Détection du bureau et des périphériques..."

UTIL_SESSION="$(id -un 2>/dev/null)"
if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ]; then UTIL_SESSION="$SUDO_USER"; fi

# Première version "x.y[.z]" trouvée dans un texte
premiere_version() { grep -oE '[0-9]+(\.[0-9]+)+' | head -1; }

# --- Bureau + Wayland/X11 ---
BUREAU_NOM=""
SESSION_TYPE=""
if [ "$(id -u)" -ne 0 ]; then
    BUREAU_NOM="${XDG_CURRENT_DESKTOP:-}"
    case "${XDG_SESSION_TYPE:-}" in wayland|x11) SESSION_TYPE="$XDG_SESSION_TYPE" ;; esac
fi
# Lancé depuis SSH, en root, ou variables absentes : on demande à loginctl
if { [ -z "$BUREAU_NOM" ] || [ -z "$SESSION_TYPE" ]; } && command -v loginctl >/dev/null 2>&1; then
    while read -r sid; do
        [ -z "$sid" ] && continue
        t=$(loginctl show-session "$sid" -p Type --value 2>/dev/null)
        if [ "$t" = "wayland" ] || [ "$t" = "x11" ]; then
            [ -z "$SESSION_TYPE" ] && SESSION_TYPE="$t"
            [ -z "$BUREAU_NOM" ] && BUREAU_NOM=$(loginctl show-session "$sid" -p Desktop --value 2>/dev/null)
            break
        fi
    done < <(loginctl list-sessions --no-legend 2>/dev/null | awk -v u="$UTIL_SESSION" '$3==u{print $1}')
fi
BUREAU_VERSION=""
case "${BUREAU_NOM^^}" in
    *KDE*|*PLASMA*) command -v plasmashell >/dev/null 2>&1 && BUREAU_VERSION=$(QT_QPA_PLATFORM=offscreen timeout 5 plasmashell --version 2>/dev/null | premiere_version) ;;
    *CINNAMON*)     command -v cinnamon >/dev/null 2>&1 && BUREAU_VERSION=$(timeout 5 cinnamon --version 2>/dev/null | premiere_version) ;;
    *BUDGIE*)       command -v budgie-desktop >/dev/null 2>&1 && BUREAU_VERSION=$(timeout 5 budgie-desktop --version 2>/dev/null | premiere_version) ;;
    *GNOME*)        command -v gnome-shell >/dev/null 2>&1 && BUREAU_VERSION=$(timeout 5 gnome-shell --version 2>/dev/null | premiere_version) ;;
    *XFCE*)         command -v xfce4-session >/dev/null 2>&1 && BUREAU_VERSION=$(timeout 5 xfce4-session --version 2>/dev/null | head -1 | premiere_version) ;;
    *MATE*)         command -v mate-session >/dev/null 2>&1 && BUREAU_VERSION=$(timeout 5 mate-session --version 2>/dev/null | premiere_version) ;;
esac
BUREAU_JSON="{\"nom\":\"$(json_str "${BUREAU_NOM:0:50}")\",\"version\":\"$(json_str "${BUREAU_VERSION:0:20}")\",\"session\":\"$(json_str "$SESSION_TYPE")\"}"

# --- Impression (CUPS) ---
# Valeur d'un attribut dans la sortie de "lpoptions -p" : nom='texte avec espaces' ou nom=valeur
attr_lpoptions() {
    local v
    v=$(printf '%s' "$1" | grep -oE "(^| )$2=('[^']*'|\"[^\"]*\"|([^ \\\\]|\\\\.)*)" | head -1)
    v="${v#*=}"; v="${v#\'}"; v="${v%\'}"; v="${v#\"}"; v="${v%\"}"
    printf '%s' "$v" | sed -e 's/\\\(.\)/\1/g'
}
CUPS_ETAT="absent"
IMPR_DEFAUT=""
IMPR_ITEMS=""
if command -v lpstat >/dev/null 2>&1; then
    CUPS_ETAT="inactif"
    if systemctl is-active --quiet cups.service 2>/dev/null || systemctl is-active --quiet cups.socket 2>/dev/null \
       || systemctl is-active --quiet org.cups.cupsd.service 2>/dev/null; then
        CUPS_ETAT="actif"
    fi
    if [ "$CUPS_ETAT" = "actif" ]; then
        IMPR_DEFAUT=$(timeout 10 lpstat -d 2>/dev/null | awk -F': ' '/system default destination:/{print $2; exit}')
        nb_impr=0
        while read -r nom_impr; do
            [ -z "$nom_impr" ] && continue
            nb_impr=$((nb_impr + 1)); [ "$nb_impr" -gt 10 ] && break
            opts=$(timeout 10 lpoptions -p "$nom_impr" 2>/dev/null)
            modele=$(attr_lpoptions "$opts" printer-make-and-model)
            etat_num=$(attr_lpoptions "$opts" printer-state)
            raisons=$(attr_lpoptions "$opts" printer-state-reasons)
            # Seulement des mots-clés techniques (ex : media-empty-error), 5 maximum
            raisons_json=$(printf '%s' "$raisons" | tr ',' '\n' | grep -E '^[a-z0-9-]{1,40}$' | grep -v '^none$' | head -5 \
                | awk 'BEGIN{ORS=""} {printf "%s\"%s\"", (NR>1?",":""), $0}')
            case ",$raisons," in
                *,paused,*) etat="pause" ;;
                *-error,*)  etat="erreur" ;;
                *)  case "$etat_num" in
                        3) etat="prete" ;; 4) etat="impression" ;; 5) etat="erreur" ;; *) etat="inconnu" ;;
                    esac ;;
            esac
            travaux=$(timeout 10 lpstat -o "$nom_impr" 2>/dev/null | grep -c . || true)
            [[ "$travaux" =~ ^[0-9]+$ ]] || travaux=0
            # Niveaux d'encre/toner : connus de CUPS, sinon demandés à l'imprimante (IPP).
            niv=$(attr_lpoptions "$opts" marker-levels)
            noms=$(attr_lpoptions "$opts" marker-names)
            if [ -z "$niv" ] && command -v ipptool >/dev/null 2>&1; then
                uri=$(attr_lpoptions "$opts" device-uri)
                if [[ "$uri" =~ ^ipps?:// ]]; then
                    ipp=$(timeout 8 ipptool -tv "$uri" get-printer-attributes.test 2>/dev/null)
                    niv=$(printf '%s\n' "$ipp" | awk -F' = ' '/marker-levels \(/{print $2; exit}')
                    noms=$(printf '%s\n' "$ipp" | awk -F' = ' '/marker-names \(/{print $2; exit}')
                fi
            fi
            niveaux_json=""
            if [ -n "$niv" ]; then
                IFS=',' read -r -a tab_niv <<< "$niv"
                IFS=',' read -r -a tab_noms <<< "$noms"
                for i in "${!tab_niv[@]}"; do
                    [ "$i" -ge 8 ] && break
                    n="${tab_niv[$i]// /}"
                    # -1, -2, -3 = niveau inconnu pour CUPS : on ne l'envoie pas
                    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -le 100 ] || continue
                    nm="${tab_noms[$i]:-}"; nm="${nm#"${nm%%[![:space:]]*}"}"
                    niveaux_json="${niveaux_json}${niveaux_json:+,}{\"nom\":\"$(json_str "${nm:0:40}")\",\"pct\":$n}"
                done
            fi
            item="{\"nom\":\"$(json_str "${nom_impr:0:100}")\",\"modele\":\"$(json_str "${modele:0:100}")\",\"etat\":\"$etat\",\"raisons\":[${raisons_json}],\"travaux\":$travaux"
            [ -n "$niveaux_json" ] && item="${item},\"niveaux\":[${niveaux_json}]"
            item="${item}}"
            IMPR_ITEMS="${IMPR_ITEMS}${IMPR_ITEMS:+,}$item"
        done < <(timeout 10 lpstat -p 2>/dev/null | awk '/^printer /{print $2}')
    fi
fi
IMPRESSION_JSON="{\"cups\":\"$CUPS_ETAT\",\"defaut\":\"$(json_str "${IMPR_DEFAUT:0:100}")\",\"imprimantes\":[${IMPR_ITEMS}]}"

# --- USB (sans les hubs, adaptateurs Bluetooth internes ni éléments système) ---
USB_ITEMS=""
USB_ETAT="absent"
if command -v lsusb >/dev/null 2>&1; then
    USB_ETAT="ok"
    nb_usb=0
    while read -r id nom_usb; do
        [ -z "$id" ] && continue
        case "$id" in 1d6b:*) continue ;; esac
        printf '%s' "$nom_usb" | grep -qiE '(^|[^a-z])hub([^a-z]|$)|billboard|bluetooth' && continue
        nb_usb=$((nb_usb + 1)); [ "$nb_usb" -gt 30 ] && break
        nom_usb="$(printf '%s' "$nom_usb" | sed -E 's/[[:space:]]+$//')"
        [ -z "$nom_usb" ] && nom_usb="Appareil inconnu"
        USB_ITEMS="${USB_ITEMS}${USB_ITEMS:+,}{\"id\":\"$(json_str "$id")\",\"nom\":\"$(json_str "${nom_usb:0:100}")\"}"
    done < <(lsusb 2>/dev/null | sed -nE 's/^Bus [0-9]+ Device [0-9]+: ID ([0-9a-f]{4}:[0-9a-f]{4}) ?(.*)$/\1 \2/p')
fi
USB_JSON="{\"etat\":\"$USB_ETAT\",\"appareils\":[${USB_ITEMS}]}"

# --- Bluetooth : état + NOMBRE d'appareils appairés seulement ---
# Ni nom d'appareil (souvent un prénom : « AirPods de Marie »), ni adresse MAC (25/11/2026).
BT_ETAT="absent"
BT_NB=0
if ls /sys/class/bluetooth/hci* >/dev/null 2>&1; then
    if ! command -v bluetoothctl >/dev/null 2>&1; then
        BT_ETAT="outil_absent"
    elif ! systemctl is-active --quiet bluetooth.service 2>/dev/null; then
        BT_ETAT="service_inactif"
    else
        # timeout : bluetoothctl attend indéfiniment si le service ne répond pas
        if timeout 5 bluetoothctl show 2>/dev/null | grep -q 'Powered: yes'; then BT_ETAT="actif"; else BT_ETAT="eteint"; fi
        liste=$(timeout 5 bluetoothctl devices Paired 2>/dev/null | grep '^Device ')
        [ -z "$liste" ] && liste=$(timeout 5 bluetoothctl paired-devices 2>/dev/null | grep '^Device ')
        BT_NB=$(printf '%s\n' "$liste" | grep -c '^Device ' || true)
        [[ "$BT_NB" =~ ^[0-9]+$ ]] || BT_NB=0
    fi
fi
BLUETOOTH_JSON="{\"etat\":\"$BT_ETAT\",\"nb\":$BT_NB}"

# --- Installeurs de logiciels disponibles ---
inst() { command -v "$1" >/dev/null 2>&1 && echo true || echo false; }
INSTALLEURS_JSON="{\"yay\":$(inst yay),\"paru\":$(inst paru),\"flatpak\":$(inst flatpak),\"snap\":$(inst snap)}"

PERIPHERIQUES_JSON="{\"impression\":$IMPRESSION_JSON,\"usb\":$USB_JSON,\"bluetooth\":$BLUETOOTH_JSON,\"installeurs\":$INSTALLEURS_JSON}"

# ================================================================
#  CONSTRUCTION DU JSON FINAL
# ================================================================
step "Envoi du rapport à RebelDonky..."

CAT_MANQ_JSON="[]"
if [ "${#CATEGORIES_MANQUANTES[@]}" -gt 0 ]; then
    items=""
    for c in "${CATEGORIES_MANQUANTES[@]}"; do
        items="${items}${items:+,}\"$c\""
    done
    CAT_MANQ_JSON="[$items]"
fi

MESURES_ABSENTES_JSON=""
for cle in "${!MESURES_ABSENTES[@]}"; do
    MESURES_ABSENTES_JSON="${MESURES_ABSENTES_JSON}${MESURES_ABSENTES_JSON:+,}\"$cle\":\"${MESURES_ABSENTES[$cle]}\""
done
MESURES_ABSENTES_JSON="{$MESURES_ABSENTES_JSON}"

PAYLOAD=$(cat <<EOF
{
  "hostname": "$(json_str "$HOSTNAME_VAL")",
  "os_famille": "linux",
  "distro": "$(json_str "$DISTRO")",
  "distro_like": "$(json_str "$DISTRO_LIKE")",
  "scan_partiel": $SCAN_PARTIEL,
  "categories_manquantes": $CAT_MANQ_JSON,
  "disque": $DISQUE_JSON,
  "smart": $SMART_JSON,
  "ram": $RAM_JSON,
  "cpu": $CPU_JSON,
  "temperature": $TEMP_JSON,
  "updates": $UPDATES_JSON,
  "services_echec": $SERVICES_JSON,
  "erreurs_jour": $ERREURS_JOUR,
  "erreurs_detail": $ERREURS_DETAIL_JSON,
  "docker": $DOCKER_JSON,
  "batterie": $BATTERIE_JSON,
  "materiel": $MATERIEL_JSON,
  "redemarrage": $REDEMARRAGE_JSON,
  "sauvegarde": $SAUVEGARDE_JSON,
  "bureau": $BUREAU_JSON,
  "peripheriques": $PERIPHERIQUES_JSON,
  "mesures_absentes": $MESURES_ABSENTES_JSON
}
EOF
)

# --http1.1 : la couche PowerBoost d'O2switch bloque silencieusement (0 octet,
# jamais de timeout naturel) les POST avec corps envoyés en HTTP/2.
REPONSE=$(curl -sS --http1.1 -X POST "$API_URL" \
    --connect-timeout 10 --max-time 30 \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/json" \
    --data "$PAYLOAD")
CURL_EXIT=$?

if [ "$CURL_EXIT" -ne 0 ]; then
    echo "Erreur : le serveur RebelDonky n'a pas répondu à temps (code curl $CURL_EXIT)." >&2
    echo "Réessaie dans quelques minutes." >&2
    exit 1
fi

if [ -z "$REPONSE" ]; then
    echo "Erreur : pas de réponse du serveur." >&2
    exit 1
fi

echo
echo "================================================================"
if command -v jq >/dev/null 2>&1; then
    success=$(echo "$REPONSE" | jq -r '.success')
    if [ "$success" = "true" ]; then
        score=$(echo "$REPONSE" | jq -r '.score')
        echo "  Score de santé : $score / 100"
        echo "  Alertes principales :"
        echo "$REPONSE" | jq -r '.alertes[]?' | sed 's/^/    - /'
        echo "  Rapport complet : $(echo "$REPONSE" | jq -r '.rapport_url')"
    else
        echo "  Échec : $(echo "$REPONSE" | jq -r '.message')"
    fi
elif command -v python3 >/dev/null 2>&1; then
    python3 - "$REPONSE" <<'PYEOF'
import json, sys
try:
    r = json.loads(sys.argv[1])
except ValueError:
    print("  Réponse illisible :", sys.argv[1])
    sys.exit()
if r.get("success"):
    print(f"  Score de santé : {r.get('score')} / 100")
    print("  Alertes principales :")
    for a in r.get("alertes", []):
        print(f"    - {a}")
    print(f"  Rapport complet : {r.get('rapport_url')}")
else:
    print("  Échec :", r.get("message"))
PYEOF
else
    echo "$REPONSE"
fi
echo "================================================================"
