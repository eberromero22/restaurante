-- Menú real de Al Toque. Ejecutar DESPUÉS de schema.sql, una sola vez.
-- Todo se puede editar después desde Panel > Menú.

insert into categories (name, position) values
  ('Combos', 0), ('Hamburguesas', 1), ('Perros', 2), ('Pepitos', 3), ('Salchipapa', 4), ('Bebidas', 5);

insert into products (category_id, name, description, price_usd)
select c.id, v.name, v.description, v.price
from categories c
join (values
  ('Combos', 'Combo 1', '2 hamburguesas clásicas + papa a la francesa + refresco 1.35L.', 10),
  ('Combos', 'Combo 2', '4 hamburguesas clásicas + papa a la francesa + refresco 1.35L.', 20),

  ('Hamburguesas', 'Hamburguesa Carne', '150gr de carne, tocineta, queso amarillo, papas, lechuga, tomate, cebolla, salsa de la casa, mayonesa, mostaza, salsa de tomate.', 6.5),
  ('Hamburguesas', 'Hamburguesa Pollo', '150gr de pollo, tocineta, queso amarillo, papas, lechuga, tomate, cebolla, salsa de la casa, mayonesa, mostaza, salsa de tomate.', 6.5),
  ('Hamburguesas', 'Hamburguesa Doble', '300gr de proteína, tocineta, queso amarillo, papas, lechuga, tomate, cebolla, salsa de la casa, mayonesa, mostaza, salsa de tomate.', 8.5),
  ('Hamburguesas', 'Hamburguesa Triple', '450gr de proteína, tocineta, queso amarillo, papas, lechuga, tomate, cebolla, salsa de la casa, mayonesa, mostaza, salsa de tomate.', 10.5),
  ('Hamburguesas', 'Hamburguesa Chuleta Ahumada', '150gr de chuleta ahumada, tocineta, queso amarillo, papas, lechuga, tomate, cebolla, salsa de la casa, mayonesa, mostaza, salsa de tomate.', 7.5),

  ('Perros', 'Perro Normal', 'Salchicha, papa, ensalada rallada, lechuga, salsa, mayonesa, mostaza, salsa rosada, queso de año.', 2.5),
  ('Perros', 'Perro Especial', 'Salchicha, papa, ensalada rallada, lechuga, queso amarillo, jamón, salsa, mayonesa, mostaza, salsa rosada, queso de año.', 4.5),
  ('Perros', 'Perro Con Huevo', 'Salchicha, huevo, papa, ensalada rallada, lechuga, salsa, mayonesa, mostaza, salsa rosada, queso de año.', 3.5),
  ('Perros', 'Perro Polaco', 'Salchicha Polaca, papa, ensalada rallada, lechuga, queso amarillo, jamón, salsa, mayonesa, mostaza, salsa rosada, queso de año.', 5.5),
  ('Perros', 'Perro Alemán', 'Salchicha alemana, jamón, queso amarillo, papa, ensalada rallada, lechuga, salsa, mayonesa, mostaza, salsa rosada, queso de año.', 5.5),
  ('Perros', 'Perro Con Carne', '200gr de carne, jamón, queso amarillo, papa, ensalada rallada, lechuga, salsa, mayonesa, mostaza, salsa rosada, queso de año.', 6.5),
  ('Perros', 'Perro Con Pollo', '200gr de pollo, jamón, queso amarillo, papa, ensalada rallada, lechuga, salsa, mayonesa, mostaza, salsa rosada, queso de año.', 6.5),
  ('Perros', 'Perro Mixto', '100gr de carne, 100gr de pollo, jamón, queso amarillo, maíz, tocineta, papa, ensalada rallada, lechuga, salsa, mayonesa, mostaza, salsa rosada, queso de año.', 7.5),

  ('Pepitos', 'Pepito De Pollo', '450gr de pollo, papa, tocineta, jamón, queso amarillo, queso parmesano.', 16),
  ('Pepitos', 'Pepito De Carne', '450gr de carne, papa, tocineta, jamón, queso amarillo, queso parmesano.', 16),
  ('Pepitos', 'Pepito Mixto', '225gr de carne, 225gr de pollo, 225gr de chorizo, papa, tocineta, jamón, queso amarillo, queso parmesano.', 16.5),

  ('Salchipapa', 'Salchipapa Sencilla', 'Salchicha, papa, jamón, queso amarillo, salsa, mayonesa, salsa de queso.', 6),
  ('Salchipapa', 'Salchipapa Pollo', '300gr de pollo, 300gr de papa, salchicha, maíz, tocineta, queso amarillo, jamón, salsa, mayonesa, salsa de queso.', 10),
  ('Salchipapa', 'Salchipapa Especial de la Casa', '500gr de pollo, 500gr de papa, salchicha, maíz, tocineta, queso amarillo, jamón, salsa, mayonesa, salsa de queso.', 16),

  ('Bebidas', 'Refresco 2L', null, 2.5),
  ('Bebidas', 'Refresco 1.5L', null, 2),
  ('Bebidas', 'Refresco 1.25L', null, 1.5),
  ('Bebidas', 'Refresco 1L', null, 1.5),
  ('Bebidas', 'Refresco 350ml', null, 1.5),
  ('Bebidas', 'Jugo yukery', null, 1.5),
  ('Bebidas', 'Malta desechable', null, 1.5),
  ('Bebidas', 'Jugo natural', null, 1.5)
) as v(cat, name, description, price) on v.cat = c.name;

-- Los combos solo se venden lunes (1) y miércoles (3)
update products set days = '{1,3}' where category_id = (select id from categories where name = 'Combos');
