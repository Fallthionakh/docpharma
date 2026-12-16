# DOCPHARMA

Dossier pharmaceutique du patient, géré par la pharmacie. Application web pensée pour le mobile et la tablette.

## Fonctions
- Plusieurs pharmacies, rôles super admin, pharmacien titulaire et assistant ; chaque pharmacie voit ses patients et peut en partager avec une autre (lecture seule ou lecture et écriture, révocable).
- Fiche patient : identité, âge et tranche d'âge, téléphone, contact d'urgence, prescripteur, structure d'origine, date, terrain (grossesse, diabète, HTA…), allergies.
- Photo de profil par la caméra et galerie de plusieurs images (ordonnances, résultats, plaies) avec agrandissement.
- Constantes : poids, taille, IMC, tension, glycémie, pouls, température, avec alerte en couleur selon l'âge et l'état. Seuils modifiables dans l'application.
- Tableau de bord : alertes à traiter, patients à recontrôler, graphiques.

## État actuel
Aperçu en un seul fichier (`index.html`), sans serveur. Les données sont fictives et restent dans le navigateur (localStorage). Les profils sont simulés.

Pour l'utiliser en vrai, il faudra une base de données avec des comptes sécurisés (prochaine étape, selon l'hébergement choisi).

## Lancer
Ouvrir `index.html` dans un navigateur, ou activer GitHub Pages sur la branche `main`.
