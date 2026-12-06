-- Données fictives pour le test de bout en bout. Aucune donnée réelle.
CREATE TABLE clients (
  id serial PRIMARY KEY,
  nom text NOT NULL,
  email text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE commandes (
  id serial PRIMARY KEY,
  client_id integer NOT NULL REFERENCES clients (id),
  montant numeric(12, 2) NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE paiements (
  id serial PRIMARY KEY,
  commande_id integer NOT NULL REFERENCES commandes (id),
  montant numeric(12, 2) NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO clients (nom, email) VALUES
  ('Client Exemple Un', 'client1@example.com'),
  ('Client Exemple Deux', 'client2@example.com'),
  ('Client Exemple Trois', 'client3@example.com');

INSERT INTO commandes (client_id, montant, created_at) VALUES
  (1, 25000, now() - interval '2 days'),
  (2, 140000, now() - interval '1 day'),
  (3, 9900, now());

INSERT INTO paiements (commande_id, montant) VALUES
  (1, 25000),
  (2, 140000);
