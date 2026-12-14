FROM markoshust/magento-nginx:1.28-0

USER root:root

COPY ./conf/default.conf /etc/nginx/conf.d/
RUN printf '%s\n' \
    'fastcgi_param  MAGE_RUN_CODE      $MAGE_RUN_CODE;' \
    'fastcgi_param  MAGE_RUN_TYPE      $MAGE_RUN_TYPE;' \
    >> /etc/nginx/fastcgi_params

USER app:app
