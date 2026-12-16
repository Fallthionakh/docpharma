# DOCPHARMA

Dossier pharmaceutique du patient, géré par la pharmacie. Application web pensée pour le mobile et la tablette.

## Fonctions
- Plusieurs pharmacies, rôles super admin, pharmacien titulaire et assistant ; chaque pharmacie voit ses patients et peut en partager avec une autre (lecture seule ou lecture et écriture, révocable).
- Fiche patient : identité, âge et tranche d'âge, téléphone, contact d'urgence, prescripteur, structure d'origine, date, terrain (grossesse, diabète, HTA…), allergies.
- Photo de profil par la caméra et galerie de plusieurs images (ordonnances, résultats, plaies) avec agrandissement.
- Constantes : poids, taille, IMC, tension, glycémie, pouls, température, avec alerte en couleur selon l'âge et l'état. Seuils modifiables dans l'application.
- Tableau de bord : alertes à traiter, patients à recontrôler, graphiques.

## Fonctionnement
- `index.html` : l'application réelle. Connexion par email et mot de passe, données dans Supabase (projet FAMMSIM, tables préfixées `dp_`), photos dans un espace de stockage privé (`dp-patient-files`).
- `demo.html` : la version de démonstration avec des patients fictifs, sans serveur.
- `supabase/migrations/001_docpharma.sql` : schéma, règles d'accès (RLS) : chaque pharmacie ne voit que ses patients et ceux qu'on lui partage.
- `supabase/functions/admin-users` : fonction serveur (déployée sous le nom `dp-admin-users`) qui crée les comptes avec un mot de passe provisoire, retire un compte d'une pharmacie et réinitialise un mot de passe (super admin).

## Rôles
- **Super admin** : crée les pharmacies et tous les comptes, voit toutes les pharmacies.
- **Pharmacien titulaire** : gère l'équipe et les seuils de sa pharmacie, partage des patients.
- **Assistant** : crée les dossiers et saisit les constantes.

## Mise en ligne
Le site est servi par GitHub Pages depuis la branche `main`.
