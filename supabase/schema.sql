-- Schéma de l'espace guilde (lot 1 : sorties Raid-Helper, calendrier, appel).
-- À exécuter une fois dans Supabase > SQL Editor. Ré-exécutable sans perte : rien n'est supprimé.
--
-- Sécurité : le navigateur ne lit/écrit qu'à travers ces règles (RLS). Les droits viennent de la table
-- acces, remplie uniquement par l'Edge Function verifier-role après lecture des rôles Discord par le bot.

-- Qui est qui : une ligne par compte connecté, rafraîchie à chaque ouverture de l'espace.
create table if not exists public.acces (
  user_id    uuid primary key references auth.users on delete cascade,
  discord_id text not null,
  pseudo     text,
  membre     boolean not null,
  officier   boolean not null,
  maj        timestamptz not null default now()
);
-- serveur : présent sur le Discord, même sans rôle (invité : peut seulement signer la charte) ;
-- gestion : rôle de gestion du site
alter table public.acces add column if not exists serveur boolean not null default false;
alter table public.acces add column if not exists gestion boolean not null default false;

-- Sorties importées de Raid-Helper (id = identifiant de l'événement Raid-Helper).
create table if not exists public.sorties (
  id          text primary key,
  titre       text,
  description text,
  debut       timestamptz not null,
  fin         timestamptz,
  chef        text,
  maj         timestamptz not null default now()
);

-- Inscriptions Raid-Helper, remplacées à chaque synchronisation de la sortie.
-- classe vaut aussi Absence, Late, Tentative ou Bench selon le bouton choisi dans Discord.
create table if not exists public.inscriptions (
  sortie_id  text references public.sorties on delete cascade,
  discord_id text,
  nom        text,
  classe     text,
  spe        text,
  role       text,
  position   int,
  inscrit_le timestamptz,
  primary key (sortie_id, discord_id)
);

-- Appel d'une soirée. joueur = identifiant Discord, ou le nom tapé pour un joueur non inscrit.
create table if not exists public.appel (
  sortie_id  text references public.sorties on delete cascade,
  joueur     text,
  nom        text not null,
  etat       text not null check (etat in ('present', 'retard', 'absent_prevenu', 'absent', 'banc')),
  retard_min int check (retard_min >= 0),
  modifie_par text,
  modifie_le  timestamptz,
  primary key (sortie_id, joueur)
);

-- Trace de chaque saisie ou correction de l'appel.
create table if not exists public.appel_journal (
  id          bigint generated always as identity primary key,
  sortie_id   text,
  joueur      text,
  etat        text,
  retard_min  int,
  modifie_par text,
  modifie_le  timestamptz
);

-- Droits : un rôle vérifié il y a plus d'un jour ne compte plus (l'ouverture de l'espace le revérifie).
create or replace function public.est_membre() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select membre from public.acces where user_id = auth.uid() and maj > now() - interval '1 day'), false)
$$;
create or replace function public.sur_serveur() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select serveur from public.acces where user_id = auth.uid() and maj > now() - interval '1 day'), false)
$$;
create or replace function public.est_gestion() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select gestion from public.acces where user_id = auth.uid() and maj > now() - interval '1 day'), false)
$$;
create or replace function public.est_officier() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select officier from public.acces where user_id = auth.uid() and maj > now() - interval '1 day'), false)
$$;

-- Identifiant Discord du compte connecté (pour les règles « mes lignes »).
create or replace function public.mon_discord() returns text
language sql stable security definer set search_path = '' as $$
  select discord_id from public.acces where user_id = auth.uid()
$$;

-- L'auteur d'une saisie est fixé par la base (impossible à falsifier), puis la saisie est journalisée.
create or replace function public.tracer_appel() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.modifie_par := (select pseudo from public.acces where user_id = auth.uid());
  new.modifie_le := now();
  return new;
end $$;
drop trigger if exists tracer_appel on public.appel;
create trigger tracer_appel before insert or update on public.appel
  for each row execute function public.tracer_appel();
-- journal en AFTER : un upsert qui corrige une ligne déclenche les deux BEFORE (insert puis update), un seul AFTER
create or replace function public.journaliser_appel() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.appel_journal (sortie_id, joueur, etat, retard_min, modifie_par, modifie_le)
  values (new.sortie_id, new.joueur, new.etat, new.retard_min, new.modifie_par, new.modifie_le);
  return null;
end $$;
drop trigger if exists journaliser_appel on public.appel;
create trigger journaliser_appel after insert or update on public.appel
  for each row execute function public.journaliser_appel();
-- corrections journalisées deux fois avant ce correctif : le doublon (même instant) est retiré
delete from public.appel_journal a using public.appel_journal b
  where a.id > b.id and (a.sortie_id, a.joueur, a.etat, a.modifie_par, a.modifie_le) is not distinct from (b.sortie_id, b.joueur, b.etat, b.modifie_par, b.modifie_le)
    and a.retard_min is not distinct from b.retard_min;

-- Retrait d'un joueur de l'appel (non inscrit ajouté par erreur) : journalisé avec l'état « retire ».
create or replace function public.tracer_retrait() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.appel_journal (sortie_id, joueur, etat, retard_min, modifie_par, modifie_le)
  values (old.sortie_id, old.joueur, 'retire', null, (select pseudo from public.acces where user_id = auth.uid()), now());
  return old;
end $$;
drop trigger if exists tracer_retrait on public.appel;
create trigger tracer_retrait after delete on public.appel
  for each row execute function public.tracer_retrait();

alter table public.acces         enable row level security;
alter table public.sorties       enable row level security;
alter table public.inscriptions  enable row level security;
alter table public.appel         enable row level security;
alter table public.appel_journal enable row level security;

-- Date de la dernière synchronisation réussie (délai de 5 minutes entre deux synchronisations) :
-- ligne 1 Raid-Helper, ligne 2 roster (lot 5).
create table if not exists public.synchro (
  id int primary key check (id in (1, 2)),
  le timestamptz not null
);
alter table public.synchro drop constraint if exists synchro_id_check;
alter table public.synchro add constraint synchro_id_check check (id in (1, 2));
alter table public.synchro enable row level security;

-- acces et synchro : aucune règle, seul le serveur (clé service) y touche.
-- (select …) autour des fonctions de droits : évaluées une fois par requête et non pour chaque ligne.
drop policy if exists lire on public.sorties;
create policy lire on public.sorties for select using ((select public.est_membre()));
drop policy if exists lire on public.inscriptions;
create policy lire on public.inscriptions for select using ((select public.est_membre()));
drop policy if exists lire on public.appel;
-- lot 4 : chaque membre lit aussi ses propres lignes d'appel (« Mon suivi »)
create policy lire on public.appel for select
  using ((select public.est_officier()) or ((select public.est_membre()) and joueur = (select public.mon_discord())));
drop policy if exists saisir on public.appel;
create policy saisir on public.appel for insert with check ((select public.est_officier()));
drop policy if exists corriger on public.appel;
create policy corriger on public.appel for update using ((select public.est_officier()));
drop policy if exists retirer on public.appel;
create policy retirer on public.appel for delete using ((select public.est_officier()));
drop policy if exists lire on public.appel_journal;
create policy lire on public.appel_journal for select using ((select public.est_officier()));

-- ===== Lot 2 : préparer la soirée =====

-- Composition : un officier valide un inscrit ou le met en liste d'attente.
create table if not exists public.composition (
  sortie_id   text references public.sorties on delete cascade,
  joueur      text,
  statut      text not null check (statut in ('valide', 'attente')),
  modifie_par text,
  modifie_le  timestamptz,
  primary key (sortie_id, joueur)
);
create or replace function public.signer() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.modifie_par := (select pseudo from public.acces where user_id = auth.uid());
  new.modifie_le := now();
  return new;
end $$;
drop trigger if exists signer on public.composition;
create trigger signer before insert or update on public.composition
  for each row execute function public.signer();

-- Absences longues : chaque membre déclare les siennes ; joueur et nom fixés par la base.
create table if not exists public.absences (
  id     bigint generated always as identity primary key,
  joueur text not null,
  nom    text,
  du     date not null,
  au     date not null check (au >= du),
  motif  text
);
create or replace function public.proprietaire_absence() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  select discord_id, pseudo into new.joueur, new.nom from public.acces where user_id = auth.uid();
  return new;
end $$;
drop trigger if exists proprietaire_absence on public.absences;
create trigger proprietaire_absence before insert or update on public.absences
  for each row execute function public.proprietaire_absence();

alter table public.composition enable row level security;
alter table public.absences    enable row level security;

drop policy if exists lire on public.composition;
create policy lire on public.composition for select using ((select public.est_membre()));
drop policy if exists ecrire on public.composition;
create policy ecrire on public.composition for all using ((select public.est_officier())) with check ((select public.est_officier()));

drop policy if exists lire on public.absences;
create policy lire on public.absences for select using ((select public.est_officier()) or joueur = (select public.mon_discord()));
drop policy if exists ecrire on public.absences;
create policy ecrire on public.absences for all
  using ((select public.est_membre()) and joueur = (select public.mon_discord()))
  with check ((select public.est_membre()) and joueur = (select public.mon_discord()));

-- Joueurs absents un jour donné, pour tous les membres (sans le motif, qui reste privé).
create or replace function public.absents(jour date) returns setof text
language sql stable security definer set search_path = '' as $$
  select joueur from public.absences where jour between du and au and public.est_membre()
$$;

-- Cibles de composition par sortie (sans ligne : valeurs par défaut de la page, 2 / 5 / 13).
create table if not exists public.cibles (
  sortie_id text primary key references public.sorties on delete cascade,
  tanks     int check (tanks >= 0),
  soigneurs int check (soigneurs >= 0),
  dps       int check (dps >= 0)
);
alter table public.cibles enable row level security;
drop policy if exists lire on public.cibles;
create policy lire on public.cibles for select using ((select public.est_membre()));
drop policy if exists ecrire on public.cibles;
create policy ecrire on public.cibles for all using ((select public.est_officier())) with check ((select public.est_officier()));

-- ===== Lot 3 : personnages et loots =====

-- Personnages : chaque membre gère les siens ; joueur et propriétaire fixés par la base.
create table if not exists public.personnages (
  id           bigint generated always as identity primary key,
  joueur       text not null,
  proprietaire text,
  nom          text not null,
  classe       text,
  spe          text,
  principal    boolean not null default false,
  unique (joueur, nom)
);
create unique index if not exists un_principal on public.personnages (joueur) where principal;
create or replace function public.proprietaire_personnage() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  -- sans utilisateur : création automatique par la synchronisation Raid-Helper (clé service), valeurs gardées
  if auth.uid() is null then return new; end if;
  select discord_id, pseudo into new.joueur, new.proprietaire from public.acces where user_id = auth.uid();
  return new;
end $$;
drop trigger if exists proprietaire_personnage on public.personnages;
create trigger proprietaire_personnage before insert or update on public.personnages
  for each row execute function public.proprietaire_personnage();

-- Loots : saisis par les officiers. Destination joueur (avec type +1/+2/+3), désenchanté ou banque.
create table if not exists public.loots (
  id            bigint generated always as identity primary key,
  sortie_id     text references public.sorties on delete set null,
  le            timestamptz not null default now(),
  objet         text not null,
  boss          text,
  destination   text not null default 'joueur' check (destination in ('joueur', 'desenchante', 'banque')),
  personnage_id bigint references public.personnages on delete set null,
  joueur        text,
  nom           text,
  personnage    text,
  type          text check (type in ('+1', '+2', '+3')),
  modifie_par   text,
  modifie_le    timestamptz,
  check (destination <> 'joueur' or joueur is not null)
);
-- auteur et date fixés par la base ; joueur et noms recopiés du personnage (gardés s'il est supprimé)
create or replace function public.preparer_loot() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  -- mise à null de personnage_id par la base (personnage ou sortie supprimés) : rien d'autre ne change
  -- (de même pour un rattachement : l'auteur et la date du loot restent ceux d'origine)
  if pg_trigger_depth() > 1 or current_setting('royaume.rattachement', true) = 'oui' then return new; end if;
  new.modifie_par := (select pseudo from public.acces where user_id = auth.uid());
  new.modifie_le := now();
  if new.destination <> 'joueur' then
    new.personnage_id := null; new.joueur := null; new.nom := null; new.personnage := null; new.type := null;
  elsif new.personnage_id is not null then
    select joueur, proprietaire, nom into new.joueur, new.nom, new.personnage from public.personnages where id = new.personnage_id;
  end if;
  return new;
end $$;
drop trigger if exists preparer_loot on public.loots;
create trigger preparer_loot before insert or update on public.loots
  for each row execute function public.preparer_loot();

alter table public.personnages enable row level security;
alter table public.loots       enable row level security;

drop policy if exists lire on public.personnages;
create policy lire on public.personnages for select using ((select public.est_membre()));
drop policy if exists ecrire on public.personnages;
create policy ecrire on public.personnages for all
  using ((select public.est_membre()) and joueur = (select public.mon_discord()))
  with check ((select public.est_membre()) and joueur = (select public.mon_discord()));

drop policy if exists lire on public.loots;
-- un membre lit ses loots et le butin des soirées où il était en raid (Présent ou Retard ; le banc ne compte pas)
create policy lire on public.loots for select using ((select public.est_officier()) or ((select public.est_membre()) and (
  joueur = (select public.mon_discord()) or exists (select 1 from public.appel a where a.sortie_id = loots.sortie_id
    and a.joueur = (select public.mon_discord()) and a.etat in ('present', 'retard')))));
drop policy if exists ecrire on public.loots;
create policy ecrire on public.loots for all using ((select public.est_officier())) with check ((select public.est_officier()));

-- Statistiques d'appel par joueur (lot 1 bis), depuis une date ou depuis le début (null).
-- Exécutée avec les droits de l'appelant : un officier voit tout ; un membre ne lit que ses lignes d'appel,
-- donc seuls ses chiffres sont justes (la page filtre sur son identifiant).
-- Le banc n'est ni une présence ni une absence : exclu des soirées, compté à part (« mis au banc »).
-- Inscrit = inscription Raid-Helper autre que « Absence ». Seules comptent les sorties dont l'appel a été fait.
drop function if exists public.stats_joueurs(timestamptz); -- colonnes de retour modifiées
create function public.stats_joueurs(depuis timestamptz default null)
returns table (joueur text, nom text, soirees int, presents int, retards int, retard_moyen int,
               absents_prevenus int, absents int, bancs int,
               inscrits int, inscrits_valides int, inscrits_presents int, inscrits_bancs int,
               loots int, dernier_loot text, dernier_loot_le timestamptz)
language sql stable set search_path = '' as $$
  with a as (select * from public.appel),
       i as (select sortie_id, discord_id as joueur, nom from public.inscriptions where classe is distinct from 'Absence'),
       l as (select coalesce(a.sortie_id, i.sortie_id) as sortie_id, coalesce(a.joueur, i.joueur) as joueur,
                    coalesce(a.nom, i.nom) as nom, a.etat, a.retard_min, i.joueur is not null as inscrit, c.statut
             from a full join i on i.sortie_id = a.sortie_id and i.joueur = a.joueur
             left join public.composition c on c.sortie_id = coalesce(a.sortie_id, i.sortie_id)
                                           and c.joueur = coalesce(a.joueur, i.joueur))
  select l.joueur,
         (array_agg(l.nom order by s.debut desc))[1], -- nom le plus récent
         (count(*) filter (where l.etat <> 'banc'))::int,
         (count(*) filter (where l.etat in ('present', 'retard')))::int,
         (count(*) filter (where l.etat = 'retard'))::int,
         round(avg(l.retard_min) filter (where l.etat = 'retard'))::int,
         (count(*) filter (where l.etat = 'absent_prevenu'))::int,
         (count(*) filter (where l.etat = 'absent'))::int,
         (count(*) filter (where l.etat = 'banc'))::int,
         (count(*) filter (where l.inscrit))::int,
         (count(*) filter (where l.inscrit and l.statut = 'valide'))::int,
         (count(*) filter (where l.inscrit and l.etat in ('present', 'retard')))::int,
         (count(*) filter (where l.inscrit and l.etat = 'banc'))::int,
         -- loots reçus sur la période ; dernier loot depuis toujours
         (select count(*)::int from public.loots o where o.joueur = l.joueur and (depuis is null or o.le >= depuis)),
         (select o.objet from public.loots o where o.joueur = l.joueur order by o.le desc limit 1),
         (select max(o.le) from public.loots o where o.joueur = l.joueur)
  from l join public.sorties s on s.id = l.sortie_id
  where (depuis is null or s.debut >= depuis)
    and exists (select 1 from public.appel x where x.sortie_id = s.id)
  group by l.joueur
$$;

-- ===== Lot 4 : signature de la charte =====

-- Une signature par joueur ; joueur, nom et date fixés par la base.
create table if not exists public.signatures (
  joueur  text primary key,
  nom     text,
  le      timestamptz not null default now()
);
-- ancienne colonne version (signature par version de la charte) : la charte n'a qu'une version ;
-- un joueur signataire de plusieurs versions garde sa première signature
delete from public.signatures a using public.signatures b where a.joueur = b.joueur and (a.le, a.ctid) > (b.le, b.ctid);
alter table public.signatures drop column if exists version;
do $$ begin
  if not exists (select 1 from pg_constraint where conrelid = 'public.signatures'::regclass and contype = 'p') then
    alter table public.signatures add primary key (joueur);
  end if;
end $$;
create or replace function public.signer_charte() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  select discord_id, pseudo into new.joueur, new.nom from public.acces where user_id = auth.uid();
  new.le := now();
  new.annoncee := false;
  return new;
end $$;
drop trigger if exists signer_charte on public.signatures;
create trigger signer_charte before insert on public.signatures
  for each row execute function public.signer_charte();

-- annoncee : annonce faite dans le salon des officiers (Edge Function annoncer-signature) ;
-- les signatures antérieures à l'annonce sont considérées comme annoncées ; les nouvelles partent à false (trigger)
alter table public.signatures add column if not exists annoncee boolean not null default true;
alter table public.signatures enable row level security;
-- tout compte présent sur le Discord (membre ou invité sans rôle) signe ; une signature ne se modifie pas,
-- seule la gestion du site la retire (signature indésirable : le Discord a une invitation publique)
drop policy if exists lire on public.signatures;
create policy lire on public.signatures for select
  using ((select public.est_officier()) or (select public.est_gestion()) or ((select public.sur_serveur()) and joueur = (select public.mon_discord())));
drop policy if exists signer on public.signatures;
create policy signer on public.signatures for insert with check ((select public.sur_serveur()));
drop policy if exists retirer on public.signatures;
create policy retirer on public.signatures for delete using ((select public.est_gestion()));

-- Signataires, affichés publiquement sous la charte (charte.html, sans connexion), dans l'ordre de signature.
create or replace function public.signataires() returns setof text
language sql stable security definer set search_path = '' as $$
  select nom from public.signatures where nom is not null order by le, nom
$$;
grant execute on function public.signataires() to anon;

-- Comptes connus de l'espace (onglet Gestion du site).
create or replace function public.comptes()
returns table (pseudo text, serveur boolean, membre boolean, officier boolean, gestion boolean, maj timestamptz)
language sql stable security definer set search_path = '' as $$
  select pseudo, serveur, membre, officier, gestion, maj from public.acces where public.est_gestion() order by maj desc
$$;

-- ===== Rattachement d'un joueur ajouté à la main (« nom:… ») à son compte Discord (officiers) =====
-- Son appel, ses loots et ses notes passent sous l'identifiant Discord (joueur du roster, ou inscrit au moins une fois sur
-- Raid-Helper) ; une soirée où les deux figurent garde la ligne Discord.
-- Les changements d'appel sont journalisés (auteur = l'officier) ; les loots gardent leur auteur et leur date.
create or replace function public.rattacher(ancien text, nouveau text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  n text := coalesce((select pseudo from public.roster where joueur = nouveau),
    (select nom from public.inscriptions where discord_id = nouveau order by inscrit_le desc nulls last limit 1));
begin
  if not public.est_officier() then raise exception 'réservé aux officiers'; end if;
  if ancien not like 'nom:%' or n is null then raise exception 'rattachement impossible'; end if;
  delete from public.appel a where a.joueur = ancien
    and exists (select 1 from public.appel b where b.sortie_id = a.sortie_id and b.joueur = nouveau);
  update public.appel set joueur = nouveau, nom = n where joueur = ancien;
  perform set_config('royaume.rattachement', 'oui', true);
  update public.loots set joueur = nouveau, nom = n where joueur = ancien;
  perform set_config('royaume.rattachement', '', true);
  update public.notes set joueur = nouveau where joueur = ancien; -- table du lot 5
end $$;

-- ===== Personnages créés automatiquement (pseudo + classe + spé + rôle de l'inscription Raid-Helper) =====
-- La synchronisation crée ceux des nouvelles inscriptions ; ici, rattrapage des inscriptions déjà importées
-- (même nom que dans synchro-raidhelper : rôle omis s'il redit la classe).
insert into public.personnages (joueur, proprietaire, nom, classe, spe)
select discord_id, nom,
       concat_ws(' ', nom, classe, spe, case when regexp_replace(role, 's$', '') = classe then null else role end), classe, spe
from public.inscriptions
where discord_id is not null and nom is not null and classe is not null
  and classe not in ('Absence', 'Late', 'Tentative', 'Bench')
on conflict (joueur, nom) do nothing;

-- ===== Réglages du site (onglet Gestion du site) =====
-- annonce_signature : modèle du message du bot à chaque signature de la charte (sobre, proclamation, recrue, minimal)
create table if not exists public.reglages (
  cle    text primary key,
  valeur text not null
);
alter table public.reglages enable row level security;
drop policy if exists gerer on public.reglages;
create policy gerer on public.reglages for all using ((select public.est_gestion())) with check ((select public.est_gestion()));

-- ===== Lot 5 : roster et recrues =====

-- Roster : comptes du serveur Discord avec leur grade. invite : rôle Invité (joueur d'une autre guilde invité en raid,
-- la charte ne le concerne pas) ; sans_role : aucun rôle (veut en général intégrer la guilde).
-- Rempli uniquement par l'Edge Function synchro-roster (bot, clé service) ; lisible par les membres.
create table if not exists public.roster (
  joueur  text primary key,  -- identifiant Discord
  pseudo  text not null,
  grade   text not null,
  arrivee timestamptz,       -- arrivée sur le serveur Discord
  maj     timestamptz not null default now()
);
alter table public.roster drop constraint if exists roster_grade_check;
alter table public.roster add constraint roster_grade_check check (grade in ('gm', 'officier', 'membre', 'postulant', 'invite', 'sans_role'));
alter table public.roster enable row level security;
drop policy if exists lire on public.roster;
-- chacun lit aussi sa propre ligne (un postulant sans accès membre voit sa demande de passage)
create policy lire on public.roster for select using ((select public.est_membre()) or joueur = (select public.mon_discord()));

-- non_signataires() remplacée par la liste roster + signatures de l'espace
drop function if exists public.non_signataires();

-- Postulants : demande de passage membre, faite par le postulant lui-même après avoir signé la charte.
-- La synchronisation ne touche pas à la colonne ; elle est effacée dès que le joueur n'est plus postulant.
alter table public.roster add column if not exists demande_passage timestamptz;
create or replace function public.effacer_demande() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.grade <> 'postulant' then new.demande_passage := null; end if;
  return new;
end $$;
drop trigger if exists effacer_demande on public.roster;
create trigger effacer_demande before update on public.roster
  for each row execute function public.effacer_demande();

create or replace function public.demander_passage() returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare
  le timestamptz;
begin
  if not exists (select 1 from public.signatures where joueur = public.mon_discord()) then
    raise exception 'signez d''abord la charte';
  end if;
  update public.roster set demande_passage = coalesce(demande_passage, now())
    where joueur = public.mon_discord() and grade = 'postulant'
    returning demande_passage into le;
  if le is null then raise exception 'réservé aux postulants'; end if;
  return le;
end $$;

-- Vote de passage membre (étape 3) : les officiers ouvrent un vote pour un postulant puis le clôturent
-- (Edge Function scrutin, qui envoie et ferme les MP du bot). Votent les membres, officiers et le chef de guilde du roster,
-- sur le site (voter) ou par les boutons du MP (Edge Function interactions-discord). Vote anonyme : chacun ne lit que
-- son vote ; les officiers lisent le décompte et les commentaires sans nom (decompte).
create table if not exists public.scrutins (
  id         bigint generated always as identity primary key,
  candidat   text not null,  -- identifiant Discord du postulant
  pseudo     text not null,
  ouvert_le  timestamptz not null default now(),
  ouvert_par text not null,
  mp_echecs  int not null default 0, -- MP que le bot n'a pas pu envoyer (MP fermés)
  clos_le    timestamptz,
  clos_par   text,
  pour int, contre int, abstention int -- décompte final, figé à la clôture (journal des décisions, étape 5)
);
create unique index if not exists scrutins_un_ouvert on public.scrutins (candidat) where clos_le is null;

create table if not exists public.votes (
  scrutin     bigint not null references public.scrutins on delete cascade,
  votant      text not null,  -- identifiant Discord
  choix       text check (choix in ('pour', 'contre', 'abstention')), -- null : pas encore voté
  commentaire text check (length(commentaire) <= 1000),
  le          timestamptz,
  salon       text, message text, -- MP du bot (fermé à la clôture)
  primary key (scrutin, votant)
);

-- membre, officier ou chef de guilde du roster (pas les postulants, invités ni comptes sans rôle)
create or replace function public.est_votant() returns boolean
language sql stable security definer set search_path = '' as $$
  select public.est_membre() and exists (select 1 from public.roster where joueur = public.mon_discord() and grade in ('gm', 'officier', 'membre'))
$$;

alter table public.scrutins enable row level security;
drop policy if exists lire on public.scrutins;
create policy lire on public.scrutins for select using ((select public.est_officier()) or (clos_le is null and (select public.est_votant())));
alter table public.votes enable row level security;
drop policy if exists lire on public.votes;
create policy lire on public.votes for select using (votant = (select public.mon_discord()));

-- choix ou commentaire null : inchangé ; commentaire vide : effacé. Réservée au serveur (voter, interactions-discord).
create or replace function public.enregistrer_vote(s bigint, qui text, c text, com text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.scrutins where id = s and clos_le is null) then raise exception 'ce vote est clos'; end if;
  if not exists (select 1 from public.roster where joueur = qui and grade in ('gm', 'officier', 'membre')) then
    raise exception 'réservé aux membres de la guilde';
  end if;
  insert into public.votes as v (scrutin, votant, choix, commentaire, le) values (s, qui, c, nullif(trim(com), ''), now())
  on conflict (scrutin, votant) do update set choix = coalesce(excluded.choix, v.choix),
    commentaire = case when com is null then v.commentaire else excluded.commentaire end, le = now();
end $$;
revoke execute on function public.enregistrer_vote(bigint, text, text, text) from public, anon, authenticated;

create or replace function public.voter(s bigint, c text default null, com text default null) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.est_membre() then raise exception 'réservé aux membres de la guilde'; end if;
  perform public.enregistrer_vote(s, public.mon_discord(), c, com);
end $$;

-- officiers : décompte et commentaires (sans nom, dans un ordre aléatoire)
create or replace function public.decompte(s bigint)
returns table (pour int, contre int, abstention int, votants int, electeurs int, commentaires text[])
language sql stable security definer set search_path = '' as $$
  select count(*) filter (where choix = 'pour')::int, count(*) filter (where choix = 'contre')::int,
         count(*) filter (where choix = 'abstention')::int, count(choix)::int,
         (select count(*)::int from public.roster where grade in ('gm', 'officier', 'membre')),
         array_agg(commentaire order by random()) filter (where commentaire is not null)
  from public.votes where scrutin = s and public.est_officier()
$$;

-- clôture (Edge Function scrutin) : décompte figé en une seule instruction ; aucune ligne si déjà clos
drop function if exists public.clore(bigint, text);
create function public.clore(s bigint, par text) returns setof public.scrutins
language sql security definer set search_path = '' as $$
  update public.scrutins set clos_le = now(), clos_par = par,
    pour = (select count(*) from public.votes where scrutin = s and choix = 'pour'),
    contre = (select count(*) from public.votes where scrutin = s and choix = 'contre'),
    abstention = (select count(*) from public.votes where scrutin = s and choix = 'abstention')
  where id = s and clos_le is null returning *
$$;
revoke execute on function public.clore(bigint, text) from public, anon, authenticated;

-- Inactivité (étape 4) : réglages de la fenêtre « Inactifs », modifiables par les officiers.
-- inactivite_semaines : délai sans présence à l'appel (4 par défaut) ; inactivite_debut : début du suivi (AAAA-MM-JJ,
-- par défaut la première soirée appelée), un joueur jamais appelé n'est pas inactif avant ce délai après cette date.
drop policy if exists inactivite on public.reglages;
create policy inactivite on public.reglages for all
  using ((select public.est_officier()) and cle in ('inactivite_semaines', 'inactivite_debut'))
  with check ((select public.est_officier()) and cle in ('inactivite_semaines', 'inactivite_debut'));

-- Journal des décisions et notes sur les joueurs (étape 5), réservés aux officiers. L'auteur est fixé par la base à
-- l'écriture et ne change plus. Décisions : seul l'auteur modifie ou supprime.
-- Notes : une note d'officiers est lisible, modifiable et supprimable par tous les officiers (chaque modification ou
-- suppression est gardée dans notes_journal) ; une note cachée (perso) seulement par son auteur. La gestion du site
-- lit et supprime toutes les notes, cachées comprises.
-- Les votes clos (scrutins) s'affichent aussi dans le journal, en lecture seule.
create table if not exists public.decisions (
  id         bigint generated always as identity primary key,
  le         date not null default current_date, -- date de la décision
  sujet      text not null check (length(sujet) between 1 and 200),
  decision   text not null check (length(decision) between 1 and 4000),
  auteur     text,  -- identifiant Discord
  auteur_nom text
);
create table if not exists public.notes (
  id         bigint generated always as identity primary key,
  joueur     text not null, -- joueur concerné (identifiant Discord ou « nom:… »)
  texte      text not null check (length(texte) between 1 and 4000),
  cachee     boolean not null default false,
  le         timestamptz not null default now(),
  auteur     text,
  auteur_nom text
);

create or replace function public.fixer_auteur() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    select discord_id, pseudo into new.auteur, new.auteur_nom from public.acces where user_id = auth.uid();
  else
    new.auteur := old.auteur; new.auteur_nom := old.auteur_nom;
  end if;
  return new;
end $$;
drop trigger if exists fixer_auteur on public.decisions;
create trigger fixer_auteur before insert or update on public.decisions for each row execute function public.fixer_auteur();
drop trigger if exists fixer_auteur on public.notes;
create trigger fixer_auteur before insert or update on public.notes for each row execute function public.fixer_auteur();

alter table public.decisions enable row level security;
drop policy if exists lire on public.decisions;
create policy lire on public.decisions for select using ((select public.est_officier()));
drop policy if exists ajouter on public.decisions;
create policy ajouter on public.decisions for insert with check ((select public.est_officier()));
drop policy if exists auteur on public.decisions;
create policy auteur on public.decisions for update using ((select public.est_officier()) and auteur = (select public.mon_discord()));
drop policy if exists supprimer on public.decisions;
create policy supprimer on public.decisions for delete using ((select public.est_officier()) and auteur = (select public.mon_discord()));

alter table public.notes enable row level security;
drop policy if exists lire on public.notes;
create policy lire on public.notes for select
  using (((select public.est_officier()) and (not cachee or auteur = (select public.mon_discord()))) or (select public.est_gestion()));
drop policy if exists ajouter on public.notes;
create policy ajouter on public.notes for insert with check ((select public.est_officier()));
drop policy if exists auteur on public.notes;
-- with check : un officier ne peut pas cacher la note d'un autre
create policy auteur on public.notes for update
  using ((select public.est_officier()) and (not cachee or auteur = (select public.mon_discord())))
  with check ((select public.est_officier()) and (not cachee or auteur = (select public.mon_discord())));
drop policy if exists supprimer on public.notes;
create policy supprimer on public.notes for delete
  using (((select public.est_officier()) and (not cachee or auteur = (select public.mon_discord()))) or (select public.est_gestion()));

-- Dernière modification d'une note (signer() : pseudo et date) et trace de chaque modification ou suppression
alter table public.notes add column if not exists modifie_par text;
alter table public.notes add column if not exists modifie_le timestamptz;
drop trigger if exists signer on public.notes;
create trigger signer before update on public.notes for each row execute function public.signer();

create table if not exists public.notes_journal (
  id         bigint generated always as identity primary key,
  note       bigint not null,
  joueur     text not null,
  action     text not null check (action in ('modification', 'suppression')),
  texte      text not null, -- texte avant l'action
  cachee     boolean not null,
  auteur_nom text,          -- auteur de la note
  par        text,          -- qui a modifié ou supprimé
  le         timestamptz not null default now()
);
alter table public.notes_journal enable row level security;
drop policy if exists lire on public.notes_journal;
create policy lire on public.notes_journal for select using ((select public.est_gestion()));
create or replace function public.journaliser_note() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.notes_journal (note, joueur, action, texte, cachee, auteur_nom, par)
  values (old.id, old.joueur, case tg_op when 'DELETE' then 'suppression' else 'modification' end, old.texte, old.cachee,
          old.auteur_nom, (select pseudo from public.acces where user_id = auth.uid()));
  return null;
end $$;
drop trigger if exists journaliser_note on public.notes;
create trigger journaliser_note after update or delete on public.notes for each row execute function public.journaliser_note();
